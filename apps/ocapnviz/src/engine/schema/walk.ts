/**
 * Discovery primitives for the cascade subsystem.
 *
 * Two pure functions over `ENTITY_EDGES` and `DOC_INDEX_EDGES`: given a target entity, find every ref site that
 * points at it. The cascade operations in `cascade.ts` consume these
 * primitives to implement delete and rewrite.
 *
 * No mutation. No engine dependency. Tests live in `walk.test.ts`.
 *
 * See `docs/schema-driven-transactions.md` for the design.
 */

import type { TimelineDocument } from "../timeline.ts";
import type { EntityKind } from "./refs.ts";
import { ENTITY_EDGES, readEdgeRef } from "./edges.ts";
import { entityMapOf } from "./entity-maps.ts";
import { DOC_INDEX_EDGES, type DocIndexEdge } from "./doc-index.ts";

/** A site where an entity definition references a target entity. */
type EntityRefSite = {
	readonly entityKind: EntityKind;
	readonly entityId: string;
	readonly field: string;
};

/** Every entity in `doc.entities` that references any of the given ids of this kind. */
export function* findEntityRefs(
	doc: TimelineDocument,
	targetKind: EntityKind,
	targetIds: ReadonlySet<string>,
): Generator<EntityRefSite, void> {
	for (const entityKind of ["peer", "session", "message"] as const) {
		const edges = ENTITY_EDGES[entityKind];
		const targetEdges = edges.filter((e) => e.target === targetKind);
		if (targetEdges.length === 0) continue;
		const map = entityMapOf(doc, entityKind);
		if (!map) continue;
		for (const [id, def] of Object.entries(map)) {
			for (const edge of targetEdges) {
				const value = readEdgeRef(def, edge);
				if (typeof value === "string" && targetIds.has(value)) {
					yield {
						entityKind,
						entityId: id,
						field: String(edge.field),
					};
				}
			}
		}
	}
}

/** A site where a doc-level id-list contains the target id. */
type DocIndexRefSite = {
	readonly edge: DocIndexEdge;
	readonly indexInList: number;
};

/** Every doc-level id-list that contains `targetId` and is registered
 *  as targeting `targetKind`. */
export function findDocIndexRefs(
	doc: TimelineDocument,
	targetKind: EntityKind,
	targetId: string,
): DocIndexRefSite[] {
	const out: DocIndexRefSite[] = [];
	for (const edge of DOC_INDEX_EDGES) {
		if (edge.target !== targetKind) continue;
		const list = edge.read(doc);
		if (!list) continue;
		const idx = list.indexOf(targetId);
		if (idx === -1) continue;
		out.push({ edge, indexInList: idx });
	}
	return out;
}

/** Check the registered entity fields and document indexes after a rewrite. */
export function assertNoRefsTo(
	label: string,
	doc: TimelineDocument,
	kind: EntityKind,
	id: string,
): void {
	const entity = findEntityRefs(doc, kind, new Set([id])).next().value;
	const site = entity
		? `${entity.entityKind}/${entity.entityId}.${entity.field}`
		: findDocIndexRefs(doc, kind, id)[0]?.edge.pathName;
	if (site !== undefined) throw new Error(`${label}: ${site} still references ${kind} "${id}"`);
}
