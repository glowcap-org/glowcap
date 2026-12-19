/**
 * Cascade operations: pure functions over `TimelineDocument` that walk
 * the schema's reference graph to delete or rewrite an entity and all
 * its references.
 *
 * `cascadeRewrite` is a single-pass rewrite, every reference to
 * `oldId` becomes `newId`, including the entity definition's own key.
 *
 * Both functions return new documents. The input is not mutated.
 * The engine wraps a snapshot/rollback transaction around the call.
 * `deletePeer` / `deleteSession` / `deleteMessage` dispatch through
 * `cascadeDelete`, `rekeyEntity` through `cascadeRewrite`.
 *
 * See `docs/schema-driven-transactions.md`.
 */

import type { TimelineDocument, TimelineEvent } from "../timeline.ts";
import { collisionError, type EngineResult, err, ok, reservedIdError } from "../errors.ts";
import { isReservedEntityId } from "../../schema/entity-id.ts";
import type { EntityKind } from "./refs.ts";
import { ENTITY_EDGES, EVENT_EDGES, readEdgeRef, withEdgeRef } from "./edges.ts";
import { DOC_INDEX_EDGES, docIndexesForTarget } from "./doc-index.ts";
import { assertNoRefsTo, findEntityRefs } from "./walk.ts";
import { editEntityMap, entityMapOf, hasEntry } from "./entity-maps.ts";

type Deletions = Record<EntityKind, Set<string>>;

// A message belongs to its message id even when it also names a session
// and peers. Each observation leaves with the entity whose history it records.
function deletedObservation(ev: TimelineEvent, removed: Deletions): boolean {
	switch (ev.kind) {
		case "peer-joined":
		case "peer-updated":
		case "peer-left":
		case "peer-unobserved":
			return removed.peer.has(ev.peerId);
		case "session-opened":
		case "session-closed":
		case "session-unobserved":
		case "session-state-changed":
		case "session-endpoint-attributed":
			return removed.session.has(ev.sessionId);
		case "message-sent":
		case "message-delivered":
			return removed.message.has(ev.messageId);
	}
}

/** Rewrite every observation field that names the entity, its own
 *  id field, and the cross-references other kinds' observations
 *  carry (a session's endpoints, a message's endpoints and
 *  session). The observation log is the authored document, and the
 *  projection synthesizes a definition for any id a creation
 *  observation mentions: an observation left on the old id would
 *  resurrect a ghost there, while the renamed entity, matching no
 *  observations, would lose its derived timing.
 *
 *  Reads the reference sites out of `EVENT_EDGES` rather than
 *  listing field names, because a reference can sit INSIDE a field: a
 *  session's end is an endpoint structure and the peer it names is
 *  one property of it. A second list of field names here is exactly
 *  where that drifts from the table. */
function rewriteObservationIds(
	doc: TimelineDocument,
	kind: EntityKind,
	oldId: string,
	newId: string,
): TimelineDocument {
	const recording = doc.recording;
	if (!recording) return doc;
	let touched = false;
	const sources = recording.sources.map((src) => {
		let srcDirty = false;
		const next = src.observations.map((ev) => {
			let out = ev;
			for (const edge of EVENT_EDGES[ev.kind]) {
				if (edge.target !== kind) continue;
				if (readEdgeRef(out, edge) !== oldId) continue;
				out = withEdgeRef(out, edge, newId);
			}
			if (out === ev) return ev;
			srcDirty = true;
			return out;
		});
		if (!srcDirty) return src;
		touched = true;
		return { ...src, observations: next };
	});
	if (!touched) return doc;
	return { ...doc, recording: { ...recording, sources } };
}

function withoutEntityObservations(doc: TimelineDocument, removed: Deletions): TimelineDocument {
	const recording = doc.recording;
	if (!recording) return doc;
	let touched = false;
	const sources = recording.sources.map((src) => {
		const kept = src.observations.filter(
			(ev) => !deletedObservation(ev, removed),
		);
		if (kept.length === src.observations.length) return src;
		touched = true;
		return { ...src, observations: kept };
	});
	if (!touched) return doc;
	return { ...doc, recording: { ...recording, sources } };
}

/** Collect dependents by kind before copying any maps or filtering the recording. */
export function cascadeDelete(
	doc: TimelineDocument,
	kind: EntityKind,
	id: string,
): TimelineDocument {
	const removed: Deletions = { peer: new Set(), session: new Set(), message: new Set() };
	removed[kind].add(id);
	const pending = new Set<EntityKind>([kind]);
	for (const target of pending) {
		pending.delete(target);
		for (const ref of findEntityRefs(doc, target, removed[target])) {
			const ids = removed[ref.entityKind];
			if (ids.has(ref.entityId)) continue;
			ids.add(ref.entityId);
			pending.add(ref.entityKind);
		}
	}

	let result = doc;
	for (const target of ["peer", "session", "message"] as const) {
		const ids = removed[target];
		if (ids.size === 0) continue;
		result = editEntityMap(result, target, (map) => {
			let next: typeof map | undefined;
			for (const key of ids) {
				if (!hasEntry(map, key)) continue;
				next ??= { ...map };
				delete next[key];
			}
			return next ?? map;
		});
		for (const idx of docIndexesForTarget(target)) {
			const list = idx.read(result);
			if (!list) continue;
			const kept = list.filter((key) => !ids.has(key));
			if (kept.length !== list.length) result = idx.replace(result, kept);
		}
	}
	return withoutEntityObservations(result, removed);
}

/** Cascade-rewrite every reference to `oldId` so it points at `newId`,
 *  including the entity definition's own key. Single-pass. No cascade
 *  recursion (the entity graph is the same shape afterwards, just with
 *  one key renamed).
 *
 *  Returns a collision error if `newId` is already in use within the
 *  same category. No-op (returns the input doc) when `oldId === newId`.
 *
 *  Pure.
 */
export function cascadeRewrite(
	doc: TimelineDocument,
	kind: EntityKind,
	oldId: string,
	newId: string,
): EngineResult<TimelineDocument> {
	if (oldId === newId) return ok(doc);
	if (isReservedEntityId(newId)) return err(reservedIdError(newId));

	const map = entityMapOf(doc, kind);
	if (hasEntry(map, newId)) {
		return err(collisionError(kind, newId));
	}

	let result = doc;

	// 1. Move the entity definition under the new key, if it has one.
	if (hasEntry(map, oldId)) {
		result = editEntityMap(result, kind, (m) => {
			const def = m[oldId];
			if (def === undefined) return m;
			const nextMap = { ...m };
			delete nextMap[oldId];
			nextMap[newId] = def;
			return nextMap;
		});
	}

	// 2. Rewrite entity refs across all three entity kinds.
	for (const entityKind of ["peer", "session", "message"] as const) {
		const targetEdges = ENTITY_EDGES[entityKind].filter(
			(e) => e.target === kind,
		);
		if (targetEdges.length === 0) continue;
		result = editEntityMap(result, entityKind, (entityMap) => {
			let nextMap: typeof entityMap | null = null;
			for (const [defId, def] of Object.entries(entityMap)) {
				let nextDef = def;
				for (const edge of targetEdges) {
					if (readEdgeRef(nextDef, edge) !== oldId) continue;
					nextDef = withEdgeRef(nextDef, edge, newId);
				}
				if (nextDef === def) continue;
				nextMap ??= { ...entityMap };
				nextMap[defId] = nextDef;
			}
			return nextMap ?? entityMap;
		});
	}

	// 3. Rewrite doc-indexes.
	for (const idx of DOC_INDEX_EDGES) {
		if (idx.target !== kind) continue;
		const list = idx.read(result);
		if (!list || !list.includes(oldId)) continue;
		const nextList = list.map((x) => (x === oldId ? newId : x));
		result = idx.replace(result, nextList);
	}

	// 4. Rewrite the observations, so the projection derives for the
	//    new id instead of resurrecting the old one.
	result = rewriteObservationIds(result, kind, oldId, newId);

	assertNoRefsTo("cascadeRewrite", result, kind, oldId);
	return ok(result);
}
