// Intent names durable field coordinates. Activity describes live facts.
// Writing neither to the store constructs capabilities or holds a bearer string.
import { applyTyping } from "./lines/peer_typing.ts";
import { type DirId, dirId } from "../rust/directory_id.ts";
import { invariant } from "../../../lib/invariant.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import { NOT_ROOM_MEMBER } from "../../../lib/generated/failure_data.ts";
import { conversationById } from "./conversation_lookup.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { ROOM_SENDER } from "../../../lib/generated/protocol_data.ts";
import { placed } from "../../../lib/room/thread_line.ts";
import * as state from "../state/all.ts";
import type { RoomsTab } from "./tab.ts";
import { directoryId } from "../rust/application.ts";
import {
	isSessionConv,
	type Item,
	joinStop,
	type RoomConv,
	roomIssue,
	type SessionConv,
} from "../state/chat/conversation.ts";
import { OPERATIONS_CAPABILITIES, type OperationsCapability } from "../../../lib/generated/application_data.ts";
import type { ArchiveShareView } from "../state/chat/archive_model.ts";
import type { RoomsSession } from "./session.ts";
import type { SessionOperation } from "./changes/operation.ts";
import {
	type ActivityEvent,
	type ActivityNotice,
	type ActivityPage,
	type ConversationIntent,
	type RoomIntent,
	type WorkspaceSnapshot,
} from "./model.ts";
import { releaseActivity } from "./activity.ts";
import { keptDraft } from "./lines/drafts.ts";
import { showOwnDraft } from "./lines/own_draft.ts";
import { resolveDirectoryConnectionStatus } from "./rooms/directory_connection.ts";
import { IncomingLines } from "./lines/incoming_lines.ts";
import { type PresentedFile, presentFile } from "./lines/files.ts";
import type { AttachedSessionFiles } from "./lines/attached_files.ts";
import { ActivityRosters } from "./rooms/rosters.ts";
import { ignoredButYou, sharedHistoryOffered } from "../../../lib/text/attached.ts";
import { sayUnsentGone, sayUnsentGoneInPause, sayUnsentGoneWithAccess } from "./lines/unsent_gone.ts";
import { dropRefusedJoin, dropRefusedJoins, joinLanded } from "../state/joining/refused_joins.ts";
import { occupancyPolicy } from "../state/rooms/room_policy.ts";
import { operationSelection, operationsHeld } from "./operations/operations_selection.ts";
import { changedRoomPresentation } from "./rooms/room_presentation.ts";
import { refusalText } from "../../../lib/text/failure.ts";

type LineNotice = Extract<ActivityNotice, { kind: "line" }>;

export class StateWriter {
	readonly #tab: RoomsTab;
	readonly #session: RoomsSession;
	readonly #files: AttachedSessionFiles<PresentedFile>;
	readonly #lines: IncomingLines<PresentedFile>;
	readonly #resynchronizeHistory: () => void;
	readonly #archiveUnavailable: (key: string) => void;
	#stop: (() => void)[] = [];
	#revision: string | null = null;
	#standingVersion = "";
	#cancelled: readonly string[] = [];
	#active: string | null | undefined;
	#localSelection: RoomsSession["navigation"]["choice"];
	readonly #identities = new Map<
		string,
		{ conversation: string; inbox?: string; seat?: string; endedSeat?: string }
	>();
	readonly #announcedShares = new Set<string>();
	readonly #operationSelections = new Map<OperationsCapability, string | null>();
	readonly #presentedCommits = new WeakSet<SessionOperation>();
	readonly #rosters: ActivityRosters;
	constructor(
		tab: RoomsTab,
		session: RoomsSession,
		files: AttachedSessionFiles<PresentedFile>,
		resynchronizeHistory: () => void,
		archiveUnavailable: (key: string) => void,
	) {
		this.#tab = tab;
		this.#session = session;
		this.#files = files;
		this.#resynchronizeHistory = resynchronizeHistory;
		this.#archiveUnavailable = archiveUnavailable;
		this.#rosters = new ActivityRosters(tab.store);
		this.#lines = new IncomingLines(
			(id) => state.convByPersistId(tab.store, id)?.key ?? null,
			files,
			tab,
		);
	}
	#forgetConversation(key: string): void {
		this.#rosters.forget(key);
		this.#lines.endPresenceMoment(key);
		state.forgetConv(this.#tab.store, key);
	}
	/** Room `conversation` holds no seat. While its saved row asks to be in it,
	 * the session goes back in by itself, unless that join stopped, which
	 * `supervisionReport` says. Otherwise nothing is under way, and going back in
	 * is the reader's to ask. */
	#withoutSeat(conversation: RoomConv, row: RoomIntent, reason: string): void {
		const asked = row.reconnect !== "manual";
		if (asked && joinStop(conversation) != null) return;
		const issue = reason || roomIssue(conversation);
		state.setRoomMembership(
			this.#tab.store,
			conversation.key,
			asked ? { state: "joining", watching: row.reconnect === "watching" } : { state: "unavailable", issue },
		);
	}
	#joinMembership(conversation: SessionConv): void {
		const store = this.#tab.store;
		const current = state.getConv(store, conversation.key);
		if (current?.type !== "room" || current.membership.state === "joined") return;
		const row = conversationById(this.#session.current, conversation.persistId);
		const watching = row?.kind === "room" && row.watching === true;
		const seat = this.#identities.get(conversation.persistId)?.seat;
		state.setRoomMembership(store, conversation.key, {
			state: "joined",
			seat: seat == null ? undefined : { key: seat, watching },
		});
		// It may have landed from another tab, where nothing here was asked.
		joinLanded(store, conversation.dir, current.id);
		const own = state.dirNick(store, conversation.dir);
		if (own !== "" && this.#session.current?.intent.ignored.includes(own.toLowerCase())) {
			state.deliver(store, conversation.key, state.sysItem(store, ignoredButYou(own)));
		}
	}
	bind(): () => void {
		this.#stop = [
			this.#session.subscribe(() => this.apply()),
			this.#session.onActivity(async (delivery) => {
				const { replayed, link } = delivery;
				const page = delivery.take();
				if (page.gap) this.#resynchronizeHistory();
				try {
					await this.#session.requests.receive(page, link);
					this.activity(page, replayed);
				} finally {
					releaseActivity(page);
				}
			}),
			// The one place a change whose receipt the session no longer holds
			// ends on the page, before its gesture hears the verdict.
			this.#session.effects.onEnded((id, verdict, refusal) =>
				state.endChange(
					this.#tab.store,
					id,
					verdict === "result-expired"
						? { committed: true }
						: { committed: false, refusal: refusalText(refusal), notSent: verdict === "not-sent" },
				)
			),
		];
		this.apply();
		return () => {
			for (const stop of this.#stop.splice(0)) stop();
		};
	}
	apply(): void {
		const current = this.#session.current;
		const store = this.#tab.store;
		const cancelled = [
			...this.#session.requests.cancelledConversations,
			...this.#session.effects.cancelledConversations,
		];
		let committed: Set<string> | undefined;
		for (const operation of this.#session.pendingOperations) {
			if (!operation.committed || this.#presentedCommits.has(operation)) continue;
			this.#presentedCommits.add(operation);
			(committed ??= new Set()).add(operation.id);
		}
		if (committed != null) state.confirmSentOperations(store, committed);
		for (const cap of OPERATIONS_CAPABILITIES) {
			const selection = operationSelection(current?.intent, cap);
			if (this.#operationSelections.get(cap) !== selection) {
				this.#operationSelections.set(cap, selection);
				store.set({
					[cap]: null,
					opsSelections: { ...store.get().opsSelections, [cap]: selection },
				});
				state.setOpsRefused(store, cap, "");
			}
		}
		store.set({ access: this.#session.access });
		const opening = this.#session.openings.underWay;
		if (store.get().opening !== opening) store.set({ opening });
		const effects = [...this.#session.recoverable, ...this.#session.requests.recoverable];
		const previous = store.get().sessionEffects;
		if (effects.length !== previous.length || effects.some((id, i) => id !== previous[i])) {
			store.set({ sessionEffects: effects });
		}
		if (current == null) {
			// Access paused or withdrawn.
			const shown = [...store.get().convs.values()];
			sayUnsentGoneWithAccess(store, this.#session, shown);
			for (const row of shown) this.#forgetConversation(row.key);
			for (const id of [...store.get().dirs.keys()]) state.forgetDir(store, id);
			this.#revision = null;
			this.#active = undefined;
			this.#localSelection = undefined;
			this.#cancelled = [];
			this.#identities.clear();
			this.#announcedShares.clear();
			store.set({ homeDirectory: null, opsHeld: operationsHeld() });
			// A pause may end, so what a join asked for waits it out.
			if (this.#session.withdrawn) store.set({ refusedJoins: new Map() });
			return;
		}
		if (
			this.#revision === current.revision && this.#standingVersion === this.#session.effects.standingVersion &&
			this.#active === (this.#session.navigation.selected ?? current.intent.active) &&
			this.#localSelection === this.#session.navigation.choice &&
			cancelled.length === this.#cancelled.length && cancelled.every((id, i) => id === this.#cancelled[i])
		) return;
		this.#topology(current, new Set(cancelled));
		this.#cancelled = cancelled;
		this.#standingVersion = this.#session.effects.standingVersion;
		this.#revision = current.revision;
		this.#localSelection = this.#session.navigation.choice;
	}
	/** Lookup maps borrow presented conversations and archive shares for this pass.
	 * Retained line IDs get one scalar set per conversation, then retire. These
	 * indexes copy no rows, content or authority and never outlive the pass. */
	#topology({ intent, addresses }: WorkspaceSnapshot, cancelled: ReadonlySet<string>): void {
		const store = this.#tab.store;
		const first = this.#revision == null;
		const directories = new Set(intent.directories.map((row) => row.id));
		const conversations = new Set(
			intent.conversations.filter((row) => !cancelled.has(row.id)).map((row) => row.id),
		);
		const selected = state.activeConv(store);
		let selectionReplaced = false;
		const presented = new Map<string, SessionConv>();
		for (const row of store.get().convs.values()) {
			if (!directories.has(row.dir) || (isSessionConv(row) && !conversations.has(row.persistId))) {
				// A leave from this page asked first. One from another tab did not.
				if (isSessionConv(row) && !this.#session.effects.leaving(row.persistId, row.dir)) {
					sayUnsentGone(store, this.#session, row);
				}
				this.#forgetConversation(row.key);
				if (isSessionConv(row)) {
					this.#identities.delete(row.persistId);
					this.#session.drafts.retire(row.persistId);
					// Left, here or in another tab, so no join refused there is offered.
					if (row.type === "room" && !cancelled.has(row.persistId)) {
						dropRefusedJoin(store, row.dir, row.id);
					}
				}
			} else if (isSessionConv(row)) {
				presented.set(row.persistId, row);
			}
		}
		if (first) sayUnsentGoneInPause(store, this.#session, intent);
		for (const id of store.get().dirs.keys()) {
			if (directories.has(id)) continue;
			state.forgetDir(store, id);
			dropRefusedJoins(store, id);
			state.forgetAddress(store, (address) => directoryId(address) === id);
		}
		const homeDirectory = intent.directories.find((row) => row.home)?.id ?? null;
		if (store.get().homeDirectory !== homeDirectory) {
			store.set({ homeDirectory: homeDirectory == null ? null : dirId(homeDirectory) });
		}
		for (const [index, row] of intent.directories.entries()) {
			const id = dirId(row.id);
			// The session's dialed address, so every tab shows and shares the
			// same one. A row without one keeps the address this tab already holds.
			const held = state.openDir(
				store,
				id,
				addresses[index] ?? store.get().dirs.get(id)?.address ?? "",
			);
			const connectionPatch = resolveDirectoryConnectionStatus(row, held);
			state.patchDir(store, id, {
				requestedNick: row.nick,
				requestedAllocation: row.nickAllocation,
				nick: row.assignedNick ?? "",
				standing: this.#session.effects.standing("setDirectoryStanding", row.id, row.standing),
				...connectionPatch,
			});
		}
		for (const row of intent.conversations) {
			// Server admission can precede cancellation cleanup. The retained
			// owner still exposes its diagnostic, but its new room is not a join.
			if (cancelled.has(row.id)) continue;
			const id = dirId(row.directory);
			let existing = presented.get(row.id) ?? null;
			const identity = presentationIdentity(row);
			const previous = this.#identities.get(row.id);
			const seat = row.kind === "room" ? row.seat : undefined;
			const replaced = previous != null && previous.inbox !== row.inbox;
			const endedSeat = replaced ? previous.seat : previous?.endedSeat;
			if (existing != null && previous?.conversation !== identity) {
				selectionReplaced ||= existing.key === selected?.key;
				sayUnsentGone(store, this.#session, existing);
				this.#forgetConversation(existing.key);
				this.#session.drafts.retire(row.id);
				existing = null;
			}
			if (previous?.conversation !== identity || replaced || previous.seat !== seat) {
				this.#identities.set(row.id, {
					conversation: identity,
					inbox: row.inbox,
					seat,
					endedSeat,
				});
			}
			const conversation = existing ??
				(row.kind === "room"
					? state.ensureRoom(store, id, row.name, {
						persistId: row.id,
						publicationId: row.publication,
					})
					: state.restoreDm(
						store,
						id,
						row.peer,
						row.introduction?.registration ?? "",
						row.id,
						row.closed,
					));
			invariant(conversation != null, "a session conversation has no directory in the store");
			presented.set(row.id, conversation);
			if (row.kind === "room" && conversation.type === "room") {
				const standing = this.#session.effects.standing("setRoomStanding", row.id, row.standing);
				const standingPending = this.#session.effects.roomStandingPending(row.id);
				const changed = changedRoomPresentation(conversation, row, standing, standingPending);
				if (changed != null) state.put(store, changed);
				// A snapshot can skip the interval between two installed callbacks.
				// Their line numbers still belong to different memberships.
				// Callback replacement can precede seat adoption. Retained seat
				// authority does not make that replacement membership ready.
				const seated = row.seat != null && row.seat !== endedSeat;
				const ended = (row.seat == null || replaced) && conversation.membership.state === "joined";
				if (ended) {
					// The next seat may have sent its roster ahead of this snapshot,
					// and it sends one roster only. The last seat holds the room until
					// the next one lands, so the row may still name it here.
					const followed = seated || (row.seat != null && row.reconnect !== "manual");
					const keep = followed ? this.#rosters.hold(conversation.key) : undefined;
					this.#withoutSeat(conversation, row, sessionNotices.membershipEnded);
					this.#rosters.forget(conversation.key);
					this.#files.markLost(sessionNotices.membershipEnded, conversation.dir);
					keep?.();
				}
				if (seated) this.#joinMembership(conversation);
				else if (!ended) this.#withoutSeat(conversation, row, "");
			}
			if (row.kind === "direct" && conversation.type === "dm") {
				// Committed intent can reopen this exact peer's saved presentation.
				// Notifications cannot. Send authority and the installed callback
				// must both be held before the composer becomes live.
				const stands = row.closed ? "closed" : row.access != null && row.inbox != null ? "live" : "introducing";
				const { line } = conversation;
				if (line.state === "uncertain" && stands !== "closed") {
					if (line.saved !== stands) {
						state.put(store, { ...conversation, line: { ...line, saved: stands } });
					}
				} else if (line.state !== stands) state.put(store, { ...conversation, line: { state: stands } });
			}
			const { drafts } = this.#session;
			showOwnDraft(store, drafts, row.id, conversation.key, drafts.value(row.id, row.draft));
			if (row.kind !== "room") continue;
			// Each thread draft the session keeps reaches its composer, and one
			// it let go, because another tab sent it, empties there.
			const words = (row.threadDrafts ?? []).map((kept) => kept.word);
			for (const key of store.get().drafts.keys()) {
				const word = state.draftThread(key);
				if (word != null && state.draftConv(key) === conversation.key) words.push(word);
			}
			for (const word of new Set(words)) {
				const kept = state.draftKey(row.id, word);
				const key = state.draftKey(conversation.key, word);
				showOwnDraft(store, drafts, kept, key, drafts.value(kept, keptDraft(row, kept)));
			}
		}
		const now = store.get();
		const opsHeld = operationsHeld(intent);
		if (OPERATIONS_CAPABILITIES.some((cap) => now.opsHeld[cap] !== opsHeld[cap])) store.set({ opsHeld });
		if (now.keepHistory !== intent.keepHistory) store.set({ keepHistory: intent.keepHistory });
		const standing = this.#session.effects.standing("setStanding", null, intent.standing) ?? "";
		if (now.standing !== standing) store.set({ standing });
		if (now.ignored.size !== intent.ignored.length || intent.ignored.some((value) => !now.ignored.has(value))) {
			store.set({ ignored: new Set(intent.ignored) });
		}
		const invites = intent.invitations.map((row) => ({
			id: row.id,
			dir: dirId(row.directory),
			label: row.label,
			from: row.from,
		}));
		if (!sameRows(now.invites, invites)) store.set({ invites });
		const priorShares = store.get().archiveShares;
		const sharesById = new Map<string, ArchiveShareView>();
		for (const row of priorShares) sharesById.set(row.id, row);
		const archiveShares = (intent.archiveShares ?? []).map((row) => ({
			id: row.id,
			conversationKey: presented.get(row.channel)?.key ?? "",
			from: row.from,
			kind: row.kind,
			scopeConversation: row.conversation,
			custody: row.durable ? "durable" as const : "live" as const,
			status: sharesById.get(row.id)?.status ?? "offered",
			error: sharesById.get(row.id)?.error ?? "",
		}));
		if (!sameRows(priorShares, archiveShares)) store.set({ archiveShares });
		// A share that arrives while this page watches is announced once in its
		// conversation. The first pass only records what was already held.
		for (const share of archiveShares) {
			if (this.#announcedShares.has(share.id)) continue;
			this.#announcedShares.add(share.id);
			if (first || share.conversationKey === "" || share.status !== "offered") continue;
			state.deliver(
				store,
				share.conversationKey,
				state.sysItem(store, sharedHistoryOffered(share.from)),
			);
		}
		// Receipt acquisition may follow the live line notice. Authority, rather
		// than arrival order, decides when the exact displayed line is editable.
		for (const row of intent.conversations) {
			const conversation = presented.get(row.id);
			if (conversation == null) continue;
			const heldIds = new Set<number>();
			for (const line of row.lines ?? []) heldIds.add(line.id);
			const revisions = new Map<number, Partial<Item>>();
			for (const item of state.historyOf(store, conversation.key)) {
				if (item.kind !== "chat" || item.lineId == null) continue;
				const held = heldIds.has(item.lineId);
				if (item.held !== held) revisions.set(item.id, { held });
			}
			state.reviseItems(store, conversation.key, revisions);
		}
		const local = this.#session.navigation.selected;
		const explicit = local != null && presented.has(local) &&
			this.#session.navigation.choice !== this.#localSelection;
		const desired = local != null && presented.has(local) ? local : intent.active;
		if (this.#active !== desired || selectionReplaced || explicit) {
			this.#active = desired;
			// A background selection save preserves this tab's directory view.
			// A new local choice must leave it, even if that choice is already saved.
			if (!explicit && selected?.type === "directory" && state.getConv(store, selected.key) != null) return;
			const active = desired == null ? null : presented.get(desired);
			if (active != null) state.switchTo(store, active.key);
			else if (desired == null) state.clearConv(store);
		}
	}
	/** Present one delivery. A replayed one happened before this page was
	 * reading, so it changes what the page knows and draws nothing that was
	 * only true at the time. */
	activity(page: ActivityPage, replayed: boolean): void {
		if (page.gap || page.unavailable) {
			this.#lines.activityGap();
			this.#rosters.activityGap();
		}
		if (!replayed) this.#rosters.caughtUp();
		const event = page.event;
		if (event == null) return;
		const notice = event.notice;
		if (notice == null) return;
		const store = this.#tab.store;
		const directory = dirId(event.target.id);
		switch (event.target.kind) {
			case "archive":
				if (
					notice.kind === "unavailable" && this.#session.current?.intent.archive === event.target.id &&
					this.#session.permits("readArchive")
				) {
					this.#archiveUnavailable(event.target.id);
				}
				return;
			case "discovery":
				this.#applyDiscoveryNotice(directory, notice);
				return;
			case "directory":
				if (notice.kind === "registered") {
					state.patchDir(store, directory, {
						nick: notice.nick ?? "",
						session: "connected",
						statusText: "",
						transport: notice.transport ?? "",
					});
				}
				return;
			case "room":
			case "direct":
				this.#applyConversationNotice(event, notice, replayed);
				return;
			default: {
				const target: never = event.target.kind;
				invariant(false, `unhandled activity target: ${String(target)}`);
			}
		}
	}
	#applyDiscoveryNotice(directory: DirId, notice: ActivityNotice): void {
		const store = this.#tab.store;
		if (notice.kind === "discoverySnapshot" && notice.snapshot != null) {
			const { rooms, peers, omitted } = notice.snapshot;
			state.resetDirectoryDiscovery(store, directory, rooms, peers, omitted);
			state.patchDir(store, directory, { session: "connected", statusText: "" });
			return;
		}
		if (notice.kind !== "discoveryChanged" || notice.event == null) return;
		const change = notice.event;
		if (change.kind === "registered" || change.kind === "unregistered") {
			state.setDmable(
				store,
				directory,
				change.name,
				change.registrationId,
				change.kind === "registered",
			);
		} else if (change.kind === "truncated") {
			state.patchDir(store, directory, { listsAll: false });
		} else if (change.entry != null) {
			if (change.kind === "closed") state.dropLiveRoom(store, directory, change.entry);
			else state.setLiveRoom(store, directory, change.entry);
		}
	}
	#applyConversationNotice(event: ActivityEvent, notice: ActivityNotice, replayed: boolean): void {
		const store = this.#tab.store;
		const conversation = state.convByPersistId(store, event.target.id);
		if (conversation == null) return;
		if (notice.kind === "ended") {
			this.#lines.endPresenceMoment(conversation.key);
			const ended = RoomsError.from(notice.reason ?? "");
			const reason = ended?.detail || sessionNotices.membershipEnded;
			if (conversation.type === "dm") state.put(store, { ...conversation, line: { state: "closed" } });
			if (conversation.type === "room") {
				const identity = this.#identities.get(conversation.persistId);
				const row = conversationById(this.#session.current, conversation.persistId);
				if (identity != null && row?.kind === "room") identity.endedSeat = row.seat;
				// The session waits to be asked before it goes back in.
				state.setRoomMembership(store, conversation.key, {
					state: "unavailable",
					issue: reason,
					stopped: ended?.code ?? NOT_ROOM_MEMBER,
				});
				this.#rosters.forget(conversation.key);
			}
			this.#files.markLost(reason, conversation.dir);
			return;
		}
		if (notice.kind === "policy" && notice.policy != null) {
			state.setRoomPolicy(store, conversation.key, notice.policy);
			return;
		}
		if (notice.kind === "occupancy" && conversation.type === "room" && notice.listed != null) {
			state.setRoomPolicy(store, conversation.key, occupancyPolicy(conversation.policy, notice.listed));
			return;
		}
		if (notice.kind === "threadPublicationsChanged" && conversation.type === "room") {
			state.put(store, {
				...conversation,
				threadPublicationsRevision: (conversation.threadPublicationsRevision ?? 0) + 1,
			});
			return;
		}
		if (notice.kind === "typing") {
			// Whoever was typing when this happened is not typing now.
			if (!replayed) {
				applyTyping(this.#tab, conversation.key, notice.name ?? conversation.id, notice.on === true);
			}
			return;
		}
		if (notice.kind !== "line") return;
		this.#applyLineNotice(event, notice, conversation, replayed);
	}
	#applyLineNotice(event: ActivityEvent, notice: LineNotice, conversation: SessionConv, replayed: boolean): void {
		if (this.#hasUnjoinedSeat(conversation)) this.#joinMembership(conversation);
		const presence = notice.metadata?.presence;
		if (presence?.kind === "typing" && replayed) return;
		const text = notice.text ?? "";
		const presenceMoment = notice.metadata?.presenceMoment;
		const grouped = presenceMoment === true ? (text === "" ? "silent" : "said") : undefined;
		const room = event.target.kind === "room";
		const wasOffline = room && this.#rosters.apply(conversation.key, presence, replayed, grouped);
		const handles = event.files ?? [];
		const files: PresentedFile[] = [];
		// Transfer each wrapper before constructing its presentation source.
		// A partial conversion failure releases both converted and untouched rows.
		try {
			for (let handle = handles.shift(); handle != null; handle = handles.shift()) {
				files.push(presentFile(handle));
			}
		} catch (error) {
			for (const file of files) file.release();
			throw error;
		}
		this.#lines.apply({
			conversationId: event.target.id,
			from: notice.from ?? conversation.id,
			text,
			at: event.at,
			replayed,
			lineId: notice.marker?.id ?? null,
			change: notice.marker?.change ?? null,
			editable: this.#holdsLineHandle(event.target.id, notice.marker?.id),
			history: notice.history ?? null,
			system: room && notice.from === ROOM_SENDER,
			presence,
			wasOffline,
			presenceMoment,
			facts: notice.metadata?.facts,
			operation: notice.metadata?.operation ?? undefined,
			previewUrls: notice.previewUrls ?? [],
			links: notice.links ?? [],
			...placed(notice.place, notice.act),
			...(notice.number == null ? {} : { number: notice.number }),
			attachments: files,
		});
	}
	/** A line arriving in a room this tab holds a live seat for, but has not
	 * presented as joined, is the join evidence itself. */
	#hasUnjoinedSeat(conversation: SessionConv): boolean {
		const row = conversationById(this.#session.current, conversation.persistId);
		return conversation.type === "room" && conversation.membership.state !== "joined" &&
			row?.kind === "room" && row.seat != null && row.seat !== this.#identities.get(row.id)?.endedSeat;
	}
	/** The workspace still holds this line's handle, so the line it arrived
	 * on can be edited through it. */
	#holdsLineHandle(conversationId: string, lineId: number | undefined): boolean {
		return conversationById(this.#session.current, conversationId)
			?.lines?.some((line) => line.id === lineId) === true;
	}
}

// Presentation identity is not the custody identity in model.ts. Custody
// identity is exact authority, and a gesture fails when it moves. Room
// authority may narrow without changing the conversation. An exact direct
// registration identifies the person across reconnects and reciprocal routes.
// Callback/opening/source replacement retires authority, not that person's
// history or draft. Without a witness, a changed route retires presentation.
function presentationIdentity(row: ConversationIntent): string {
	return JSON.stringify([
		row.kind,
		row.directory,
		row.kind === "room" ? [row.id] : [row.peer, row.introduction?.registration ?? row.access],
	]);
}

function sameRows<T extends object>(left: readonly T[], right: readonly T[]): boolean {
	return left.length === right.length && left.every((row, index) => {
		const other = right[index];
		return other != null && Object.keys(row).length === Object.keys(other).length &&
			(Object.keys(row) as (keyof T)[]).every((key) => row[key] === other[key]);
	});
}
