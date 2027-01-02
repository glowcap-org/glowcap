// Operations select separately retained fields. Reads use scoped Rust
// readers. Writes run through the original command and its exact receipt.
import { type DirId, dirId } from "../../rust/directory_id.ts";
import { conversationById } from "../conversation_lookup.ts";
import { invariant } from "../../../../lib/invariant.ts";
import { sessionNotices } from "../../../../lib/text/session_notices.ts";
import * as state from "../../state/all.ts";
import type { RoomsTab } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import type { SessionRequests } from "../requests.ts";
import type { OperationsActs, OperatorReach } from "../acts.ts";
import type { OperationsCapability } from "../../../../lib/generated/application_data.ts";
import { operatorInventorySelectionChanged, operatorRoomUnfinished } from "../../../../lib/text/operation_answers.ts";
import type { OperatorCategory, OperatorFilter } from "../../../../lib/operator/vocabulary.ts";
import type { OperatorInventoryScope, RoomsOperatorState } from "../../state/operations/capabilities.ts";
import type { Coordinate, WorkspaceSnapshot } from "../model.ts";
import { ResultRecipe } from "../changes/result_recipe.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import type { RoomsManagedOperationsReader } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { roomsErrorIn } from "../../../../lib/error_codes.ts";
import { operationCommand, operationHolding, operationSelection, retireConnection } from "./operations_selection.ts";
import { mayHaveCommitted } from "../changes/operation.ts";
import { outcome } from "../changes/outcome.ts";
import { OPS_CATALOG } from "../../state/operations/catalog.ts";
import { operationsBundle } from "./operations_bundle.ts";
import { privateReadKey, revisionReadKey, type SessionReads } from "../link/reads.ts";
import { inspectCapability } from "../../rust/application.ts";
import { createOperatorActivity } from "./operator_activity.ts";
import { operatorAnswers, type OperatorAsk } from "./operator_answers.ts";
import { retireBatch } from "./operator_batch.ts";
import { followOperatorLists } from "./operator_live.ts";

/** What reads the operator's lists, which waits for a session that holds an
 * operator link to read one. A download that did not arrive is refused in
 * the page's words, and the next read asks for it again. */
function loadOperatorReader(): Promise<typeof import("./operator_reader.ts")> {
	return import("./operator_reader.ts").catch((cause: unknown) => {
		throw new LocalRefusal("part-not-loaded", { cause });
	});
}

/** Capabilities refreshed from the reader's generic snapshot, and the pane
 * each answer loads. Keyed exhaustively: a new snapshot capability without a
 * pane fails to compile rather than silently dropping its answer. */
const READER_SNAPSHOT_SETTERS = {
	listeners: state.setListeners,
	diagnostics: state.setDiagnostics,
	irc: state.setIrcGateway,
};

/** What the operations panes read of the session: the workspace and its
 * reads, the actions an operation runs, and when the link is replaced. */
export type OperationsSession =
	& Pick<
		RoomsSession,
		| "current"
		| "candidateBeforeSending"
		| "committed"
		| "press"
		| "linkEnded"
		| "linkTells"
		| "onRelink"
		| "readBeforeSending"
		| "request"
		| "requestNow"
		| "subscribe"
	>
	& {
		readonly reads: Pick<SessionReads, "run">;
		readonly requests: Pick<SessionRequests, "operations" | "replace" | "run">;
	};

type PeeringPublication = WorkspaceSnapshot["intent"]["peering"][number];

/** How a pane read reaches the workspace: `request` waits for the link as a
 * first send does, and `requestNow` never waits, for a press that has sent. */
type Reach = RoomsSession["request"];

export function operationsActs(tab: RoomsTab, session: OperationsSession): OperationsActs {
	const store = tab.store;
	let deferredOperatorRefresh = false;
	const operatorActivity = createOperatorActivity(() => {
		if (!deferredOperatorRefresh) return;
		deferredOperatorRefresh = false;
		if (holding("operator") != null) refreshInBackground("operator");
	});
	const refreshes = new Map<OperationsCapability, number>();
	function visibleOperatorFilter(): RoomsOperatorState | null {
		const visible = store.get().operator;
		return visible?.selection === operationSelection(session.current?.intent, "operator") ? visible : null;
	}
	/** The operator read under way, until the newest one ends. */
	let asking: OperatorAsk | null = null;
	const answers = operatorAnswers();
	/** The search and filter a reread of `cap` keeps: those being asked for, or
	 * those shown. */
	function filterFor(cap: OperationsCapability): Pick<RoomsOperatorState, "search" | "filter"> | null {
		if (cap !== "operator") return null;
		return asking?.selection === operationSelection(session.current?.intent, cap)
			? asking
			: visibleOperatorFilter();
	}
	function staleOperatorInventory(): boolean {
		return store.get().operator != null && visibleOperatorFilter() == null;
	}
	function holding(cap: OperationsCapability): { coordinate: Coordinate; kind?: string } | null {
		return operationHolding(session.current?.intent, cap);
	}
	function selected(cap: OperationsCapability): { coordinate: Coordinate; kind?: string } {
		const row = holding(cap);
		if (row == null) throw new LocalRefusal("operations-access-missing", { cause: cap });
		return row;
	}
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
	/** Reads `cap`'s inventory. An operator read that answers its own asker
	 * ends as its lists were answered, by this read or the one that took them.
	 * A read whose refusal the pane says ends by itself, so a press never waits
	 * on another read. */
	function refreshInventory(
		cap: OperationsCapability,
		query = "",
		filter: OperatorFilter = "",
		reach: Reach = (call) => session.request(call),
		answered = false,
	): Promise<void> {
		if (cap !== "operator") return readShown(cap, query, filter, reach, answered);
		const own = readShown(cap, query, filter, reach, answered);
		const selection = operationSelection(session.current?.intent, cap);
		const answer = answers({ selection, search: query, filter }, own);
		if (!answered) return own;
		return answer.then((refused) => {
			if (refused != null) throw refused.error;
		});
	}
	async function readShown(
		cap: OperationsCapability,
		query: string,
		filter: OperatorFilter,
		reach: Reach,
		answered: boolean,
		unasked: (() => boolean) | null = null,
	): Promise<void> {
		const row = selected(cap);
		const selection = operationSelection(session.current?.intent, cap);
		const request = (refreshes.get(cap) ?? 0) + 1;
		refreshes.set(cap, request);
		// A newer search owns its own indicator. Only a pane read holds Refresh.
		const askingPane = !answered && unasked == null;
		if (Boolean(store.get().opsReading[cap]) !== askingPane) {
			store.set({ opsReading: { ...store.get().opsReading, [cap]: askingPane } });
		}
		// A sweep owns the lists from its start, so a read begun before one
		// keeps nothing once it runs.
		const swept = operatorActivity.snapshot().sweeping;
		const current = () =>
			refreshApplies(cap, request, selection) && (swept || !operatorActivity.snapshot().sweeping) &&
			(unasked?.() ?? true);
		if (cap === "operator") asking = { selection, search: query, filter };
		try {
			await readInventory(cap, row, selection, current, query, filter, reach);
			if (current()) state.setOpsRefused(store, cap, "");
		} catch (error) {
			// The link has its own notice, and the next link reads the pane again.
			// A caller that answers for itself says the refusal where it was asked,
			// and a read no reader asked for says its own in a notice.
			if (current()) {
				if (unasked != null) noteUnasked(error);
				else if (!answered && !session.linkEnded(error)) {
					state.setOpsRefused(store, cap, refusalText(error));
				}
			}
			throw error;
		} finally {
			if (refreshes.get(cap) === request) {
				if (cap === "operator") asking = null;
				if (askingPane) store.set({ opsReading: { ...store.get().opsReading, [cap]: false } });
			}
		}
	}
	async function readInventory(
		cap: OperationsCapability,
		row: { coordinate: Coordinate; kind?: string },
		selection: string | null,
		current: () => boolean,
		query: string,
		filter: OperatorFilter,
		reach: Reach,
	): Promise<void> {
		if (GOVERNS_A_DIRECTORY.has(cap)) {
			const governs = await governed(cap, row, selection, reach);
			if (current()) state.setOpsDirectory(store, cap, governs);
		}
		if (cap === "trace") {
			const snapshot = await session.reads.run(
				revisionReadKey("trace", row.coordinate, session.current?.revision),
				() => reach((workspace) => workspace.traceSnapshot(JSON.stringify(row.coordinate))),
			);
			if (current()) state.setTracePublish(store, snapshot);
			return;
		}
		if (cap === "peering") {
			const publications = await session.reads.run(
				revisionReadKey("peering", row.coordinate, session.current?.revision),
				() => reach((workspace) => workspace.peeringSnapshot()),
			);
			if (current()) state.setPeering(store, { publications });
			return;
		}
		if (cap === "operator") {
			return readOperatorInventory(row, selection, current, query, filter, reach);
		}
		const snapshot = await read(cap, (reader) => reader.snapshot(), row, reach);
		if (!current()) return;
		READER_SNAPSHOT_SETTERS[cap](store, snapshot);
	}
	/** The rows of each list a reader asked for that no read has shown yet. */
	const moreAsked = new Map<OperatorCategory, number>();
	/** Reads the operator inventory to the depth its reader holds. A read whose
	 * page is refused keeps nothing, so the rows shown stay as they were under
	 * its refusal. */
	async function readOperatorInventory(
		row: { coordinate: Coordinate; kind?: string },
		selection: string | null,
		current: () => boolean,
		query: string,
		filter: OperatorFilter,
		reach?: Reach,
	): Promise<void> {
		await (await loadOperatorReader()).readOperatorLists(selection, query, filter, {
			snapshot: () => read("operator", (reader) => reader.operatorSnapshot(query, filter), row, reach),
			page: (state, category) => rawPage(state, category, row, reach),
			current,
			shown: visibleOperatorFilter,
			asked: moreAsked,
			keep: (lists) => {
				moreAsked.clear();
				deferredOperatorRefresh = false;
				keepOperator(lists);
			},
		});
	}
	/** Shows `lists`, which are followed from their own revision. */
	function keepOperator(lists: RoomsOperatorState): void {
		state.setRoomsOperator(store, lists);
		live.arm();
	}
	/** Says a refusal of following the lists, which no reader asked for, and
	 * answers whether it did. A link that ended has its own notice. */
	function noteUnasked(error: unknown): boolean {
		if (session.linkEnded(error)) return false;
		state.noteTrouble(store, OPS_CATALOG.operator.label, refusalText(error));
		return true;
	}
	const live = followOperatorLists({
		held: visibleOperatorFilter,
		changedSince: (revision) => read("operator", (reader) => reader.operatorChangedSince(revision)),
		refused: noteUnasked,
		// No reader asked for this read. It starts only while no read or sweep
		// runs, never holds one back, and keeps nothing once a read or sweep
		// starts or the lists stop being followed. The read says its refusal
		// in a notice while it is still the one these lists wait on.
		reread: async () => {
			const shown = visibleOperatorFilter();
			const { sweeping, reading } = operatorActivity.snapshot();
			if (shown == null || sweeping || reading) return;
			const reach: Reach = (call) => session.request(call);
			await readShown("operator", shown.search, shown.filter, reach, true, live.followed)
				// tolerant: the read says its own refusal while the lists wait on it.
				.catch(() => {});
		},
	});
	/** The next page of one of `state`'s lists, as the directory answers it. */
	function rawPage(
		state: RoomsOperatorState,
		category: OperatorCategory,
		row?: { coordinate: Coordinate; kind?: string },
		reach?: Reach,
	): Promise<unknown> {
		return read(
			"operator",
			(reader) =>
				reader.operatorPage(
					category,
					state.next[category] ?? "",
					state.search,
					state.filter,
				),
			row,
			reach,
		);
	}
	async function refresh(
		cap: OperationsCapability,
		query?: string,
		filter?: OperatorFilter,
		reach?: Reach,
		answered?: boolean,
	): Promise<void> {
		if (cap !== "operator") return refreshInventory(cap, query, filter, reach, answered);
		if (staleOperatorInventory()) state.setRoomsOperator(store, null);
		if (operatorActivity.snapshot().sweeping) {
			deferredOperatorRefresh = true;
			return;
		}
		await operatorActivity.readInventory(() => refreshInventory(cap, query, filter, reach, answered));
	}
	function refreshShownInventory(cap: OperationsCapability): Promise<void> {
		const operator = filterFor(cap);
		return refresh(cap, operator?.search, operator?.filter);
	}
	function refreshInBackground(cap: OperationsCapability): void {
		void refreshShownInventory(cap).catch((error: unknown) => {
			if (!session.linkTells(error)) {
				state.noteTrouble(store, OPS_CATALOG[cap].label, refusalText(error));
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
		expectedOperator?: OperatorInventoryScope,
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
					await read(cap, operator?.search, operator?.filter, (call) => reads.requestNow(call));
				},
			);
		} catch (error) {
			if (!session.linkTells(error)) throw error;
		}
	}
	async function revokePublication(row: PeeringPublication): Promise<void> {
		await session.requests.run("revokePeeredRoom", [row.id, JSON.stringify(row.lease)]);
		await refreshAfter("peering");
	}
	/** Wait until the directory lists `row`. One it could not list is taken
	 * back, which frees its name, and the press ends with the reason. A link
	 * lost here has its own notice, and the next one reads the pane again. */
	async function listed(row: PeeringPublication): Promise<void> {
		const lease = JSON.stringify({ role: "publicationLease", key: row.lease });
		try {
			await session.requestNow((workspace) => workspace.publicationReady(lease));
		} catch (error) {
			if (session.linkTells(error)) return;
			// tolerant: a row that could not be taken back stays with its own
			// Revoke, and the reason it was not listed is the one to say.
			await Promise.allSettled([revokePublication(row).catch(() => refreshAfter("peering"))]);
			if (roomsErrorIn(error)?.code !== "peer-unreachable") throw error;
			throw new LocalRefusal("publication-unreached", { cause: error });
		}
		await refreshAfter("peering");
	}
	const operatorReach: OperatorReach = {
		hold: () => {
			const operator = selected("operator");
			return (batch) => retireBatch(batch, (name, args) => sendOperation("operator", name, args, operator));
		},
		selection: () => operationSelection(session.current?.intent, "operator"),
		refresh: (inventory) =>
			refreshAfter("operator", inventory).catch((error) =>
				state.noteTrouble(store, sessionNotices.operationsInventory, refusalText(error))
			),
	};
	function sendOperation(
		cap: OperationsCapability,
		action: string,
		args: string[],
		row = selected(cap),
	): Promise<unknown> {
		const command = operationCommand(cap, row);
		return session.requests.run(command.name, [
			command.coordinate,
			...(row.kind == null ? [] : [row.kind]),
			action,
			...args,
		]);
	}
	async function operation(cap: OperationsCapability, action: string, args: string[]): Promise<unknown> {
		const result = await sendOperation(cap, action, args);
		await refreshAfter(cap);
		return result;
	}
	const operator = (action: string, args: string[] = []) => outcome(() => operation("operator", action, args));
	/** Revoke one exact link. A refused one may not be the link that stands, so
	 * the lists are read again to show the one that does. */
	async function revokeShown(action: string, args: string[]): Promise<string> {
		const why = await operator(action, args);
		if (why !== "") refreshInBackground("operator");
		return why;
	}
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
	return {
		operatorActivity,
		...operationsBundle(store, session),
		refreshOpsCap: refreshShownInventory,
		openBridgeConnection: (answers) =>
			operation("irc", "openConnection", [JSON.stringify(answers)]).then(
				// An answer that names no connection marks no row as the one opened.
				(id) => ({ id: typeof id === "string" ? id : "" }),
				refusalText,
			),
		closeBridgeConnection: (id) => outcome(() => connection(id, "closeConnection")),
		addBridgeLease: (id, answers) => outcome(() => connection(id, "addLease", [JSON.stringify(answers)])),
		removeBridgeLease: (id, lease) => outcome(() => connection(id, "removeLease", [lease])),
		listenerUp: (transport, options) =>
			outcome(() => operation("listeners", "up", [transport, JSON.stringify(options ?? {})])),
		listenerDown: (id) => outcome(() => operation("listeners", "down", [String(id)])),
		giveRoomStewardship: (name) => operator("giveModerator", [name]),
		giveRoomManager: (name) => operator("issueManager", [name]),
		retireOperatorRoom: async (category, row) => {
			const answer = await retireBatch(
				{ category, rows: [row] },
				(name, args) => operation("operator", name, args),
			);
			if (answer.retired === 0 || answer.refused === "") return answer.refused;
			state.toast(store, "failure", operatorRoomUnfinished(answer.refused));
			return "";
		},
		revokeRoomLink: (name, version) => revokeShown("revokeRoomLink", [name, version]),
		revokeRoomAuthority: (kind, token) => revokeShown("revokeRoomAuthority", [kind, token]),
		revokeNick: (nick, id) => operator("revokeNick", [nick, id]),
		disconnectSession: (id) => operator("disconnectSession", [id]),
		releaseOperatorReference: (id) => operator("releaseReference", [id]),
		clearOperatorTrouble: () => operator("clearTrouble"),
		resetOperatorScope: (scope) => operator("reset", [scope]),
		followOperator: live.open,
		searchOperator: (selection, search, filter) => {
			const current = operationSelection(session.current?.intent, "operator");
			if (current != null && current !== selection) return Promise.resolve(operatorInventorySelectionChanged);
			const kept = filterFor("operator");
			return outcome(() => refresh("operator", search ?? kept?.search, filter ?? kept?.filter, undefined, true));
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
		loadMoreOperator: (category, onward) =>
			outcome(() =>
				operatorActivity.readInventory(async () => {
					const shown = visibleOperatorFilter();
					if (shown == null) return;
					await (await loadOperatorReader()).loadOperatorMore(shown, category, moreAsked, {
						page: (state) => rawPage(state, category),
						shown: () => store.get().operator,
						keep: keepOperator,
						wanted: () => filterFor("operator"),
						reread: () => refreshInventory("operator", shown.search, shown.filter, undefined, true),
					}, onward);
				})
			),
		operatorReach,
		recoverRoomManager: (key) =>
			outcome(async () => {
				const row = state.getConv(store, key);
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
				// The state writer forgets every room in the turn the snapshot clears,
				// so the room read above means a snapshot is held.
				const current = session.current;
				invariant(current != null, "a projected room has a session snapshot");
				const prepared = witness(current);
				await session.requests.run(
					"recoverRoomManager",
					[JSON.stringify(operator.coordinate.key), prepared],
					(snapshot) => {
						if (witness(snapshot) !== prepared) throw new LocalRefusal("selected-access-changed");
					},
				);
			}),
		publishPeeredRoom: (key, name) =>
			outcome(async () => {
				const room = state.getConv(store, key);
				if (room?.type !== "room") throw new LocalRefusal("room-gone");
				const selected = conversationById(session.current, room.persistId);
				if (selected?.kind !== "room" || selected.access == null) {
					throw new LocalRefusal("room-access-changed");
				}
				const publisher = holding("peering");
				if (publisher == null) throw new LocalRefusal("operations-access-missing");
				await session.requests.run("publishPeeredRoom", [
					room.dir,
					name,
					JSON.stringify(selected.access),
					JSON.stringify(publisher.coordinate),
				]);
				await refreshAfter("peering");
				const row = session.current?.intent.peering.findLast((row) =>
					row.directory === room.dir && row.name === name
				);
				if (row != null) await listed(row);
			}),
		revokePeeredPublication: (id) =>
			outcome(async () => {
				const row = session.current?.intent.peering.find((row) => row.id === id);
				if (row == null) throw new LocalRefusal("publication-gone");
				await revokePublication(row);
			}),
	};
}
