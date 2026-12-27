// Operations select separately retained fields. Reads use scoped Rust
// readers. Writes run through the original command and its exact receipt.
import { projectedError } from "../../../../lib/error_codes.ts";
import { conversationById } from "./conversation_lookup.ts";
import { invariant } from "../../../../lib/invariant.ts";
import { managedSessionText as managedText } from "../../../../lib/text/managed_session.ts";
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { Committed } from "./committed.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { ManagedActions } from "./actions.ts";
import type { RoomsOperationsController } from "../../controller/session.ts";
import type { OperationsCapability } from "../../application_data.ts";
import type { OperatorReferenceKind, OperatorRetireBatch, OperatorSnapshot } from "../../../../lib/operator.ts";
import {
	operatorInventorySelectionChanged,
	operatorSweepFilterRequired,
	operatorSweepSelectionChanged,
} from "../../../../lib/text/operation_answers.ts";
import { operatorSearchHasWords } from "../../../../lib/operator_vocabulary.ts";
import { parseOperatorSnapshotJson } from "../../../../lib/operator_snapshot.ts";
import { appendOperatorPage, operatorStateOf } from "../../ops/operator_projection.ts";
import type { OperatorForgetPreview, OperatorInventoryScope, RoomsOperatorState } from "../../ops/capabilities.ts";
import { type Coordinate, fieldKey, type WorkspaceIntent, type WorkspaceSnapshot } from "./model.ts";
import { ResultRecipe } from "./result_recipe.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { formatOpsBundle, parseOpsBundleDraft } from "../../ops/bundle.ts";
import type { RoomsManagedOperationsReader } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { operationCommand, operationHolding, operationKind, operationSelection } from "./operations_selection.ts";
import { OperationsAcquisitionRefused } from "./acquisition.ts";
import { mayHaveCommitted } from "./operation.ts";
import { OPS_CATALOG } from "../../ops/catalog.ts";
import { type ManagedReads, privateReadKey, revisionReadKey } from "./reads.ts";
import { inspectCapability } from "../../application.ts";
import { type DirId, dirId } from "../../directory.ts";
import { createOperatorActivity } from "../operator_activity.ts";
import * as z from "zod/mini";
import { nonnegativeSafeInteger } from "../../../../lib/schema.ts";
import { operatorForgetReceiptInvalid } from "../../../../lib/text/operation_answers.ts";

const ForgetReceipt = z.object({
	retired: nonnegativeSafeInteger,
	remaining: nonnegativeSafeInteger,
	refused: z.string(),
});

/** Capabilities refreshed from the reader's generic snapshot, and the pane
 * each answer loads. Keyed exhaustively: a new snapshot capability without a
 * pane fails to compile rather than silently dropping its answer. */
const READER_SNAPSHOT_SETTERS = {
	listeners: store.setListeners,
	diagnostics: store.setDiagnostics,
	irc: store.setIrcGateway,
};

/** What the operations panes read of the session: the workspace and its
 * reads, the actions an operation runs, and when the link is replaced. */
export type OperationsSession =
	& Pick<
		ManagedRoomsSession,
		| "current"
		| "candidateBeforeSending"
		| "committed"
		| "press"
		| "completeOperation"
		| "linkEnded"
		| "linkTells"
		| "onRelink"
		| "readBeforeSending"
		| "request"
		| "requestNow"
		| "subscribe"
	>
	& {
		readonly reads: Pick<ManagedReads, "run">;
		readonly actions: Pick<ManagedActions, "operations" | "replace" | "run">;
	};

/** How a pane read reaches the workspace: `request` waits for the link as a
 * first send does, and `requestNow` never waits, for a press that has sent. */
type Reach = ManagedRoomsSession["request"];

/** A connection's selection ends with the act on it. The retire is the act's
 * own finish, so a loss runs it again over the next link, which reads the
 * selection first: one already gone sends nothing, and a retire that went
 * through on the lost link loses to the session's revision fence if it was
 * sent twice. A selection the session could not be read for stays, and the
 * next act on that connection finds and uses it. */
async function retireConnection(after: Committed, handle: Coordinate): Promise<void> {
	const retired = await after.readOr<WorkspaceSnapshot | null>(null, (reads) => reads.candidateNow());
	if (retired == null) return;
	const held = retired.intent.operations ?? [];
	const remaining = held.filter((entry) => entry.handle.key !== handle.key || entry.handle.role !== handle.role);
	if (remaining.length === held.length) return;
	retired.intent.operations = remaining;
	await after.replace(retired);
}

export function managedOperations(page: RoomsPageContext, session: OperationsSession): RoomsOperationsController {
	const projection = page.projection;
	let deferredOperatorRefresh = false;
	const operatorActivity = createOperatorActivity(() => {
		if (!deferredOperatorRefresh) return;
		deferredOperatorRefresh = false;
		if (holding("operator") != null) refreshInBackground("operator");
	});
	const refreshes = new Map<OperationsCapability, number>();
	function visibleOperatorFilter(): RoomsOperatorState | null {
		const visible = projection.get().operator;
		return visible?.selection === operationSelection(session.current?.intent, "operator") ? visible : null;
	}
	/** The operator read under way, until the newest one ends. */
	let asking: Pick<RoomsOperatorState, "search" | "referenceKind"> & { selection: string | null } | null = null;
	/** The search a reread of `cap` keeps: the one being asked for, or the one
	 * shown. */
	function filterFor(cap: OperationsCapability): Pick<RoomsOperatorState, "search" | "referenceKind"> | null {
		if (cap !== "operator") return null;
		return asking?.selection === operationSelection(session.current?.intent, cap)
			? asking
			: visibleOperatorFilter();
	}
	function showsOperatorScope(scope: OperatorInventoryScope): boolean {
		const current = visibleOperatorFilter();
		return current?.selection === scope.selection && current.search === scope.search &&
			current.referenceKind === scope.referenceKind;
	}
	function staleOperatorInventory(): boolean {
		return projection.get().operator != null && visibleOperatorFilter() == null;
	}
	function holding(cap: OperationsCapability): { coordinate: Coordinate; kind?: string } | null {
		return operationHolding(session.current?.intent, cap);
	}
	function selected(cap: OperationsCapability): { coordinate: Coordinate; kind?: string } {
		const row = holding(cap);
		if (row == null) throw new LocalRefusal("operations-access-missing", { cause: cap });
		return row;
	}
	const outcome = async (work: () => Promise<unknown>): Promise<string> => {
		try {
			await work();
			return "";
		} catch (error) {
			return refusalText(error);
		}
	};
	/** An answer applies only while its request is the newest for its
	 * capability and the held selection has not moved while the read was in
	 * flight. */
	function refreshApplies(cap: OperationsCapability, request: number, selection: string | null): boolean {
		return refreshes.get(cap) === request &&
			operationSelection(session.current?.intent, cap) === selection;
	}
	async function read<T>(
		cap: OperationsCapability,
		work: (reader: RoomsManagedOperationsReader) => Promise<T>,
		row = selected(cap),
		reach: Reach = (call) => session.request(call),
	): Promise<T> {
		return await session.reads.run(privateReadKey(cap), async () => {
			const reader: RoomsManagedOperationsReader = await reach((workspace) =>
				workspace.operationsReader(JSON.stringify(row.coordinate), row.kind)
			);
			try {
				return await work(reader);
			} finally {
				reader.free();
			}
		});
	}
	/** The directory a held capability governs: the authority of the address
	 * it was taken from. Read once per selection, since a held capability's
	 * address never changes. */
	const governing = new Map<string, DirId | null>();
	// Only these act on a directory's rooms: the operator's stewardships, the
	// gateway's bridged rooms, and peering's publication target.
	const GOVERNS_A_DIRECTORY: ReadonlySet<OperationsCapability> = new Set(["operator", "irc", "peering"]);
	async function governed(
		cap: OperationsCapability,
		row: { coordinate: Coordinate },
		selection: string | null,
		reach: Reach,
	): Promise<DirId | null> {
		const key = `${cap}:${selection}`;
		if (governing.has(key)) return governing.get(key) ?? null;
		const uri: string | null = await reach((workspace) => workspace.custodyRecipe(JSON.stringify(row.coordinate)));
		const authority = uri == null ? null : inspectCapability(uri)?.authority;
		const dir = authority == null ? null : dirId(authority);
		governing.set(key, dir);
		return dir;
	}
	async function refreshInventory(
		cap: OperationsCapability,
		query = "",
		kind: OperatorReferenceKind | null = null,
		reach: Reach = (call) => session.request(call),
		answered = false,
	): Promise<void> {
		const row = selected(cap);
		const selection = operationSelection(session.current?.intent, cap);
		const request = (refreshes.get(cap) ?? 0) + 1;
		refreshes.set(cap, request);
		const current = () => refreshApplies(cap, request, selection);
		if (cap === "operator") asking = { selection, search: query, referenceKind: kind };
		try {
			await readInventory(cap, row, selection, current, query, kind, reach);
			if (current()) store.setOpsRefused(projection, cap, "");
		} catch (error) {
			// The link has its own notice, and the next link reads the pane again.
			// A caller that answers for itself says the refusal where it was asked.
			if (current() && !answered && !session.linkEnded(error)) {
				store.setOpsRefused(projection, cap, refusalText(error));
			}
			throw error;
		} finally {
			if (cap === "operator" && refreshes.get(cap) === request) asking = null;
		}
	}
	async function readInventory(
		cap: OperationsCapability,
		row: { coordinate: Coordinate; kind?: string },
		selection: string | null,
		current: () => boolean,
		query: string,
		kind: OperatorReferenceKind | null,
		reach: Reach,
	): Promise<void> {
		if (GOVERNS_A_DIRECTORY.has(cap)) {
			const governs = await governed(cap, row, selection, reach);
			if (current()) store.setOpsDirectory(projection, cap, governs);
		}
		if (cap === "trace") {
			const snapshot = await session.reads.run(
				revisionReadKey("trace", row.coordinate, session.current?.revision),
				() => reach((workspace) => workspace.traceSnapshot(JSON.stringify(row.coordinate))),
			);
			if (current()) store.setTracePublish(projection, snapshot);
			return;
		}
		if (cap === "peering") {
			const publications = await session.reads.run(
				revisionReadKey("peering", row.coordinate, session.current?.revision),
				() => reach((workspace) => workspace.peeringSnapshot()),
			);
			if (current()) store.setPeering(projection, { publications });
			return;
		}
		if (cap === "operator") {
			const snapshot: OperatorSnapshot = parseOperatorSnapshotJson(
				JSON.stringify(await read(cap, (reader) => reader.operatorSnapshot(query, kind), row, reach)),
			);
			if (selection != null && current()) {
				deferredOperatorRefresh = false;
				store.setRoomsOperator(projection, operatorStateOf(snapshot, selection, query, kind));
			}
			return;
		}
		const snapshot = await read(cap, (reader) => reader.snapshot(), row, reach);
		if (!current()) return;
		READER_SNAPSHOT_SETTERS[cap](projection, snapshot);
	}
	async function refresh(
		cap: OperationsCapability,
		query?: string,
		kind?: OperatorReferenceKind | null,
		reach?: Reach,
		answered?: boolean,
	): Promise<void> {
		if (cap !== "operator") return refreshInventory(cap, query, kind, reach, answered);
		if (staleOperatorInventory()) store.setRoomsOperator(projection, null);
		if (operatorActivity.snapshot().sweeping) {
			deferredOperatorRefresh = true;
			return;
		}
		await operatorActivity.readInventory(() => refreshInventory(cap, query, kind, reach, answered));
	}
	function refreshShownInventory(cap: OperationsCapability): Promise<void> {
		const operator = filterFor(cap);
		return refresh(cap, operator?.search, operator?.referenceKind);
	}
	function refreshInBackground(cap: OperationsCapability): void {
		void refreshShownInventory(cap).catch((error: unknown) => {
			if (!session.linkTells(error)) {
				store.noteTrouble(projection, OPS_CATALOG[cap].label, refusalText(error));
			}
		});
	}
	// A new link reads again each pane this page has read, so one that failed
	// while the link was gone shows its content without a press. The operator
	// pane keeps the search it showed. A sweep owns that pane's final read.
	session.onRelink(() => {
		for (const cap of refreshes.keys()) {
			if (holding(cap) != null) refreshInBackground(cap);
		}
	});
	/** The pane's reread after a press that has sent its change. The press
	 * answers with the change, so a lost link leaves the pane as it was: the
	 * link's own notice says why, and its next link reads every pane again. Any
	 * other failure of the read is a notice, never a failed press: the change
	 * went through and the pane keeps what it showed. */
	async function refreshAfter(
		cap: OperationsCapability,
		expectedOperator?: Pick<RoomsOperatorState, "selection" | "search" | "referenceKind">,
	): Promise<void> {
		try {
			await session.committed.readOr<void>(
				undefined,
				async (reads) => {
					if (
						expectedOperator != null &&
						operationSelection(reads.current?.intent, cap) !== expectedOperator.selection
					) return;
					const operator = filterFor(cap) ?? expectedOperator;
					// The sweep owns its final read while its activity is still held.
					const read = expectedOperator == null ? refresh : refreshInventory;
					await read(cap, operator?.search, operator?.referenceKind, (call) => reads.requestNow(call));
				},
			);
		} catch (error) {
			if (!session.linkTells(error)) throw error;
		}
	}
	function sendOperation(
		cap: OperationsCapability,
		action: string,
		args: string[],
		row = selected(cap),
	): Promise<unknown> {
		const command = operationCommand(cap, row);
		return session.actions.run(command.name, [
			command.coordinate,
			...(row.kind == null ? [] : [row.kind]),
			action,
			...args,
		]);
	}
	async function operation(cap: OperationsCapability, action: string, args: string[] = []): Promise<unknown> {
		const result = await sendOperation(cap, action, args);
		await refreshAfter(cap);
		return result;
	}
	const operator = (action: string, args: string[] = []) => outcome(() => operation("operator", action, args));
	async function connection(id: string, action: string, args: string[] = []): Promise<void> {
		// A gateway connection ID is comparison data, never a custody key.
		// Acquire this exact connection for the gesture and retire its selection
		// after completion. An uncertain command retains its source for recovery.
		const gateway = selected("irc");
		await session.readBeforeSending();
		let row = session.current?.intent.operations?.find((row) =>
			row.kind === "ircConnection" && row.connection?.id === id &&
			row.connection.gateway.role === gateway.coordinate.role &&
			row.connection.gateway.key === gateway.coordinate.key
		);
		if (row == null) {
			const first = crypto.randomUUID();
			await session.press(
				first,
				({ command }) =>
					command("operations", [JSON.stringify(gateway.coordinate), "ircGateway", "connection", id], first),
				(command, after) => after.complete(command),
			);
			row = session.current?.intent.operations?.find((row) => row.connection?.operation === first);
		}
		if (row == null) throw new LocalRefusal("connection-gone");
		const handle = row.handle;
		const act = crypto.randomUUID();
		await session.press(
			act,
			({ command }) => command("operations", [JSON.stringify(handle), "ircConnection", action, ...args], act),
			async (command, after) => {
				await after.complete(command);
				await retireConnection(after, handle);
			},
		);
		await refreshAfter("irc");
	}
	async function readBundle(intent = session.current?.intent): Promise<string> {
		const entries = new Map<OperationsCapability, string>();
		for (const cap of ["operator", "listeners", "diagnostics", "irc", "trace", "peering"] as const) {
			const row = operationHolding(intent, cap);
			if (row != null) {
				const uri: string | null = await session.request((workspace) =>
					workspace.custodyRecipe(JSON.stringify(row.coordinate))
				);
				if (uri == null) throw new LocalRefusal("capability-unsavable", { cause: cap });
				entries.set(cap, uri);
			}
		}
		return formatOpsBundle(entries);
	}
	return {
		operatorActivity,
		watchOpsBundle: (changed) => {
			let previous = JSON.stringify([session.current?.intent.operators, session.current?.intent.operations]);
			return session.subscribe(() => {
				const next = JSON.stringify([session.current?.intent.operators, session.current?.intent.operations]);
				if (previous !== next) {
					previous = next;
					void Promise.resolve(changed()).catch((error) =>
						store.noteTrouble(projection, managedText.operationsInventory, refusalText(error))
					);
				}
			});
		},
		readOpsBundle: readBundle,
		replaceOpsBundle: async (raw) => {
			const snapshot = await session.candidateBeforeSending();
			const previous = await readBundle(snapshot.intent);
			try {
				const entries = parseOpsBundleDraft(raw);
				const original = {
					operators: snapshot.intent.operators,
					operations: (snapshot.intent.operations ?? []).filter((row) => row.connection == null),
				};
				const operations: NonNullable<WorkspaceIntent["operations"]> = [];
				const replacement: Pick<WorkspaceIntent, "operators" | "operations"> = { operators: [], operations };
				const previousEntries = parseOpsBundleDraft(previous);
				const imports: { coordinate: Coordinate; uri: string }[] = [];
				for (const [cap, uri] of entries) {
					const unchanged = previousEntries.get(cap) === uri ? operationHolding(snapshot.intent, cap) : null;
					const coordinate: Coordinate = unchanged?.coordinate ?? {
						role: cap === "operator" ? "operator" : "operations",
						key: fieldKey(),
					};
					if (cap === "operator") replacement.operators.push(coordinate.key);
					else operations.push({ kind: operationKind(cap), handle: coordinate });
					if (unchanged == null) imports.push({ coordinate, uri });
				}
				await session.actions.operations(original, replacement, imports);
				return { bundle: raw, failures: [] };
			} catch (error) {
				if (error instanceof OperationsAcquisitionRefused) {
					const failures = error.failures.map(({ capability, reason, advice, failure }) => ({
						capability,
						reason: advice == null ? refusalText(projectedError(failure, reason)) : `${advice} (${reason})`,
					}));
					// The draft may be repaired or discarded. Its exact refusal
					// remains in the existing bounded browser journal for inspection.
					for (const failure of failures) {
						store.noteTrouble(projection, OPS_CATALOG[failure.capability].label, failure.reason);
					}
					return {
						bundle: previous,
						failures,
					};
				}
				return { bundle: previous, failures: [{ capability: null, reason: refusalText(error) }] };
			}
		},
		refreshOpsCap: refreshShownInventory,
		openBridgeConnection: (answers) => outcome(() => operation("irc", "openConnection", [JSON.stringify(answers)])),
		closeBridgeConnection: (id) => outcome(() => connection(id, "closeConnection")),
		addBridgeLease: (id, answers) => outcome(() => connection(id, "addLease", [JSON.stringify(answers)])),
		removeBridgeLease: (id, lease) => outcome(() => connection(id, "removeLease", [lease])),
		listenerUp: (transport, options) =>
			outcome(() => operation("listeners", "up", [transport, JSON.stringify(options ?? {})])),
		listenerDown: (id) => outcome(() => operation("listeners", "down", [String(id)])),
		giveRoomStewardship: (name) => operator("giveModerator", [name]),
		giveRoomManager: (name) => operator("issueManager", [name]),
		revokeRoomStewardship: (name) => operator("revokeModerator", [name]),
		revokeRoomManager: (name) => operator("revokeManager", [name]),
		forgetRoom: (name) => operator("forgetRoom", [name]),
		previewForgetRooms: async (inventory) => {
			if (!showsOperatorScope(inventory)) return operatorInventorySelectionChanged;
			store.setOperatorForgetReceipt(projection, null);
			try {
				return await read<OperatorForgetPreview>(
					"operator",
					(reader) => reader.previewForgetRooms(inventory.search),
				);
			} catch (error) {
				return refusalText(error);
			}
		},
		forgetMatchingRooms: async (inventory, { selection, rooms }) => {
			if (!showsOperatorScope(inventory) || !operatorActivity.beginSweep()) return;
			const { selection: operator, search, referenceKind } = inventory;
			const scope = { selection: operator, search, referenceKind };
			store.setOperatorForgetReceipt(projection, { scope, answer: null });
			try {
				const answer = await sendOperation("operator", "operatorForgetMatchingRooms", [search, selection])
					.then((reply) => {
						// A separately held workspace can supply this JSON receipt.
						const parsed = z.safeParse(ForgetReceipt, reply);
						if (!parsed.success) return operatorForgetReceiptInvalid;
						const { retired, remaining, refused } = parsed.data;
						return retired + remaining === rooms.length && (remaining === 0) === (refused === "")
							? parsed.data
							: operatorForgetReceiptInvalid;
					})
					.catch(refusalText);
				store.setOperatorForgetReceipt(projection, { scope, answer });
				if (typeof answer !== "string") {
					await refreshAfter("operator", scope).catch((error) =>
						store.noteTrouble(projection, managedText.operationsInventory, refusalText(error))
					);
				}
			} finally {
				operatorActivity.endSweep();
			}
		},
		revokeRoomLink: (name) => operator("revokeRoomLink", [name]),
		revokeRoomAuthority: (kind, token) => operator("revokeRoomAuthority", [kind, token]),
		revokeNick: (nick, id) => operator("revokeNick", [nick, id]),
		disconnectSession: (id) => operator("disconnectSession", [id]),
		removeOperatorRoom: (id) => operator("removeRoom", [id]),
		releaseOperatorReference: (id) => operator("releaseReference", [id]),
		clearOperatorTrouble: () => operator("clearTrouble"),
		resetOperatorScope: (scope) => operator("reset", [scope]),
		searchOperator: (selection, query, kind) => {
			const current = operationSelection(session.current?.intent, "operator");
			return current != null && current !== selection
				? Promise.resolve(operatorInventorySelectionChanged)
				: outcome(() => refresh("operator", query, kind, undefined, true));
		},
		runOperatorInventoryAction: (selection, request) =>
			operationSelection(session.current?.intent, "operator") === selection
				? request()
				: Promise.resolve(operatorInventorySelectionChanged),
		// Either link reads the same report.
		deploymentSnapshot: () =>
			read(
				holding("operator") ? "operator" : "diagnostics",
				(reader) => reader.deploymentSnapshot(),
			),
		// The deployment controller reports completion. An inventory refresh
		// cannot tell us whether the host accepted the request.
		requestDeployment: (input) =>
			sendOperation("operator", "requestDeployment", [input]).then(
				() => null,
				(error) => ({ why: refusalText(error), unanswered: mayHaveCommitted(error) }),
			),
		loadMoreOperator: (category) =>
			outcome(() =>
				operatorActivity.readInventory(async () => {
					const current = projection.get().operator;
					if (current == null || current.next[category] == null) return;
					const selection = operationSelection(session.current?.intent, "operator");
					if (current.selection !== selection) return;
					const page = await read("operator", (reader) =>
						reader.operatorPage(
							category,
							String(current.next[category]),
							current.search,
							category === "references" ? current.referenceKind : null,
						));
					if (
						projection.get().operator === current &&
						operationSelection(session.current?.intent, "operator") === selection
					) store.setRoomsOperator(projection, appendOperatorPage(current, { ...page, category }));
				})
			),
		prepareOperatorSweep: (category, inventory) => {
			const { selection, search, referenceKind } = inventory;
			const kind = category === "references" ? referenceKind : null;
			if (!operatorSearchHasWords(search) && kind == null) return operatorSweepFilterRequired;
			const selectedNow = () => operationSelection(session.current?.intent, "operator") === selection;
			if (!selectedNow()) return operatorSweepSelectionChanged;
			const operator = selected("operator");
			return {
				search,
				referenceKind: kind,
				retireBatch: async (limit) => {
					if (!selectedNow()) return operatorSweepSelectionChanged;
					try {
						return await sendOperation("operator", "retireMatching", [
							category,
							search,
							String(limit),
							...(kind == null ? [] : [kind]),
						], operator) as OperatorRetireBatch;
					} catch (error) {
						return refusalText(error);
					}
				},
				refresh: () =>
					refreshAfter("operator", inventory).catch((error) =>
						store.noteTrouble(projection, managedText.operationsInventory, refusalText(error))
					),
			};
		},
		recoverRoomManager: (key) =>
			outcome(async () => {
				const row = store.getConv(projection, key);
				if (row?.type !== "room") throw new LocalRefusal("room-gone");
				const recipe = new ResultRecipe();
				const operator = selected("operator");
				// The witness names the admitted room by every fact that decides
				// which room it is. The worker reads the identity from its seat.
				const witness = (snapshot: WorkspaceSnapshot): string => {
					const held = recipe.conversation(snapshot, row.persistId);
					if (held.kind !== "room" || held.seat == null) {
						throw new LocalRefusal("manager-recovery-needs-membership");
					}
					if (held.control != null) throw new LocalRefusal("selected-access-changed");
					return JSON.stringify({
						id: held.id,
						directory: held.directory,
						source: held.source,
						seat: held.seat,
						access: held.access ?? undefined,
						accepted: held.accepted,
						publicEntry: held.publicEntry,
						publication: held.publication,
					});
				};
				// The projection forgets every room in the turn the snapshot clears,
				// so the room read above means a snapshot is held.
				const current = session.current;
				invariant(current != null, "a projected room has a session snapshot");
				const prepared = witness(current);
				await session.actions.run(
					"recoverRoomManager",
					[JSON.stringify(operator.coordinate.key), prepared],
					(snapshot) => {
						if (witness(snapshot) !== prepared) throw new LocalRefusal("selected-access-changed");
					},
				);
			}),
		resumeSessionEffect: (id) => outcome(() => session.completeOperation(id)),
		publishPeeredRoom: (key, name) =>
			outcome(async () => {
				const room = store.getConv(projection, key);
				if (room?.type !== "room") throw new LocalRefusal("room-gone");
				const selected = conversationById(session.current, room.persistId);
				if (selected?.kind !== "room" || selected.access == null) {
					throw new LocalRefusal("room-access-changed");
				}
				const publisher = holding("peering");
				if (publisher == null) throw new LocalRefusal("operations-access-missing");
				await session.actions.run("publishPeeredRoom", [
					room.dir,
					name,
					JSON.stringify(selected.access),
					JSON.stringify(publisher.coordinate),
				]);
				await refreshAfter("peering");
			}),
		revokePeeredPublication: (id) =>
			outcome(async () => {
				const row = session.current?.intent.peering.find((row) => row.id === String(id));
				if (row == null) throw new LocalRefusal("publication-gone");
				await session.actions.run("revokePeeredRoom", [row.id, JSON.stringify(row.lease)]);
				await refreshAfter("peering");
			}),
	};
}
