// Page gestures acquire exact receipt occurrences. Rust executes all effects.
import type { Report } from "../state/view/trouble.ts";
import type { JoinNicknameIntent } from "../state/joining/join_nick.ts";
import { invariant } from "../../../lib/invariant.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { conversationById, directoryById } from "./conversation_lookup.ts";
import type { Committed } from "./changes/committed.ts";
import type { Door, RoomsSession } from "./session.ts";
import type { SessionOperation } from "./changes/operation.ts";
import { type ConversationOpening, gaveUp } from "./rooms/openings.ts";
import { type OfferedDirect, roomOffer } from "./workspace/workspace_readiness.ts";
import { acquireDirect } from "./rooms/direct.ts";
import { createManagedRoom } from "./rooms/create_room.ts";
import {
	type ActivityPage,
	type Coordinate,
	type DirectIntent,
	fieldKey,
	type RoomIntent,
	type WorkspaceIntent,
	type WorkspaceSnapshot,
} from "./model.ts";
import type { RoomPolicy } from "../../../lib/room/policy.ts";
import {
	AcquisitionConflict,
	MAX_CONFLICT_REPREPARATIONS,
	OperationsAcquisitionRefused,
} from "./changes/acquisition.ts";
import { retainedIntentConversation } from "./changes/command_admission.ts";
import { CompletedLine } from "./lines/completed_line.ts";
import { stageRoomLink } from "./rooms/room_link.ts";
import { stageArrival } from "./rooms/arrival.ts";
import { gestureScope } from "./changes/gestures.ts";
import { SESSION_CONTENT } from "../../../lib/generated/session_content_data.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { type AcquisitionSession, HeldAcquisitions } from "./changes/held_acquisitions.ts";
import type { LinkPort, Stamp } from "./link/link_port.ts";

/** What actions use of the session: what the held acquisitions and the
 * presses it opens use, and the navigation the actions change. */
export type ActionSession =
	& AcquisitionSession
	& Door
	& Pick<RoomsSession, "navigation" | "whenReady" | "pending">;

/** Each kind can share only a task with its own result type. */
interface GestureResults {
	room: string;
	link: string | null;
	direct: DirectIntent | null;
	invite: OfferedDirect;
	action: unknown;
}
/** One press of a gesture whose later presses share its task while it runs. */
interface Gesture<T> {
	task: Promise<T>;
	signal?: AbortSignal;
}

/** The id of the room held by exactly `uri`, read through `custody`. */
async function roomEntered(
	snapshot: WorkspaceSnapshot | null,
	custody: (coordinate: string) => Promise<string | null>,
	uri: string,
): Promise<string | null> {
	for (const row of snapshot?.intent.conversations ?? []) {
		if (row.kind !== "room" || row.access == null) continue;
		if (await custody(JSON.stringify({ role: "roomAccess", key: row.access })) === uri) return row.id;
	}
	return null;
}

/** `roomEnteredBy` for a press that has sent its change: no read waits. The
 * room is the one that holds `uri`, else the row the press staged when the
 * session still holds it as a room. The answer is `undefined` when the
 * session could not be read, which is not the same as no room: an id the
 * session holds no room under is never answered. */
function roomEnteredAfter(after: Committed, uri: string, staged: string): Promise<{ id: string | null } | undefined> {
	return after.readOr<{ id: string | null } | undefined>(undefined, async (reads) => {
		const entered = await roomEntered(
			reads.current,
			(coordinate) => reads.requestNow((workspace) => workspace.custodyRecipe(coordinate)),
			uri,
		);
		if (entered != null) return { id: entered };
		const kept = reads.current?.intent.conversations.some((row) => row.kind === "room" && row.id === staged);
		return { id: kept === true ? staged : null };
	});
}

export class SessionRequests {
	readonly #session: ActionSession;
	readonly #registrationFailures = new Map<string, unknown>();
	readonly #held: HeldAcquisitions;
	readonly #link: LinkPort;
	readonly #gestures = new Map<string, Gesture<unknown>>();
	/** The room each room-link acquisition's completion found, or null when
	 * the session could not be read. */
	readonly #entered = new Map<string, string | null>();
	// The activity reader presents one cursor at a time. Keep its completed
	// arrival through a retried write to the store, even after custody acquisition is settled.
	#receivedArrival: string | null = null;
	#importState: string | null = null;
	#importing: Promise<void> | null = null;
	constructor(session: ActionSession, link: LinkPort) {
		this.#session = session;
		this.#link = link;
		this.#held = new HeldAcquisitions(session, link, (id, committed) => {
			if (committed && id.startsWith("arrival:")) this.#receivedArrival = id;
			if (id === "workspace-import" && this.#importing == null) this.#importState = null;
		});
	}
	get diagnostics() {
		return this.#held.diagnostics;
	}
	get resources() {
		return { ...this.#held.resources, gestures: this.#gestures.size };
	}
	get pending(): readonly string[] {
		return this.#held.pending;
	}
	get recoverable(): readonly string[] {
		return this.#held.recoverable;
	}
	release(id: string): Promise<void> {
		return this.#held.release(id);
	}
	get cancelledConversations(): readonly string[] {
		return this.#held.cancelledConversations;
	}
	relink(report: Report): void {
		this.#held.relink(report);
	}
	/** Ask the session to retry the membership of row `id` after it failed:
	 * a room's join, a directory's registration, or a direct conversation's
	 * opening. The session refuses an id it does not hold, and every other
	 * membership keeps waiting for its own retry. */
	retryMembership(id: string): Promise<void> {
		this.#registrationFailures.delete(id);
		return this.#link.over((link) => link.workspace.retryMembership(id));
	}
	/** Why directory `id` is not registering, or undefined while it is trying. */
	registrationFailure(id: string): unknown {
		return this.#registrationFailures.get(id);
	}
	/** Directory `id` stopped registering, or with no `error` is trying again.
	 * The session reports a retry as under way before it reports how it ended,
	 * so a failure kept after `retryMembership` is never the one before it. */
	registrationReported(id: string, error?: unknown): void {
		if (error == null) this.#registrationFailures.delete(id);
		else this.#registrationFailures.set(id, error);
		this.#session.acquisitionChanged();
	}
	recoverAcquisition(id: string): Promise<void> {
		return this.#held.recover(id);
	}
	async directory(
		id: string,
		route: string,
		nick: JoinNicknameIntent,
		home: boolean,
		signal?: AbortSignal,
	): Promise<void> {
		await this.#share(
			"action",
			JSON.stringify(["directory", id, route, nick, home]),
			() =>
				this.#held.acquire(
					sessionNotices.joiningDirectory,
					`directory:${id}`,
					(workspace) =>
						workspace.prepareDirectory(
							id,
							route,
							nick.kind === "exact" ? nick.name : nick.base,
							home,
							nick.kind === "exact",
						),
					{ intent: JSON.stringify([route, nick, home]), signal },
				),
			signal,
		);
	}
	publicRoom(
		directory: string,
		name: string,
		publication: string,
		reconnect: "watching" | "requested",
		opening?: ConversationOpening,
	): Promise<string> {
		return this.#share(
			"room",
			JSON.stringify(["publicRoom", directory, name, publication, reconnect]),
			() => this.#publicRoom(directory, name, publication, reconnect, opening),
			opening?.signal,
		);
	}
	async #publicRoom(
		directory: string,
		name: string,
		publication: string,
		reconnect: "watching" | "requested",
		opening?: ConversationOpening,
	): Promise<string> {
		const signal = opening?.signal;
		const acquisition = JSON.stringify(["publicRoom", directory, publication, reconnect]);
		if (await this.#held.recoveredIfAborted(acquisition)) {
			return this.#publicRoom(directory, name, publication, reconnect, opening);
		}
		const id = this.#held.held(acquisition)?.result ?? crypto.randomUUID();
		const selection = JSON.stringify({ id, directory, name, publication, reconnect, source: fieldKey() });
		const accepted = this.#session.current;
		const initial = await this.#session.candidateBeforeSending();
		const original = directoryById(accepted ?? initial, directory);
		if (original == null) throw new LocalRefusal("directory-gone");
		for (let attempt = 0; attempt < MAX_CONFLICT_REPREPARATIONS; attempt++) {
			signal?.throwIfAborted();
			const snapshot = attempt === 0 ? initial : await this.#session.candidateBeforeSending();
			const current = directoryById(snapshot, directory);
			if (current == null || current.access !== original.access || current.source !== original.source) {
				throw new LocalRefusal("directory-changed");
			}
			const held = snapshot.intent.conversations.find((row) =>
				row.kind === "room" && row.directory === directory && row.publication === publication
			);
			if (held != null) {
				if (this.#held.held(acquisition) != null) await this.recoverAcquisition(acquisition);
				return held.id;
			}
			try {
				await this.#held.acquire(
					sessionNotices.joiningListedRoom,
					acquisition,
					async (workspace) => {
						const request = await workspace.preparePublicRoom(snapshot.revision, selection);
						if (request == null) throw new AcquisitionConflict();
						return request;
					},
					{
						intent: JSON.stringify([directory, publication, name, reconnect]),
						result: id,
						signal,
						completed: opening == null ? undefined : () => opening.acquired(id),
					},
				);
				return id;
			} catch (error) {
				// Only a proved conflict permits preparation at a newer revision.
				// An uncertain submission remains held by the acquisition owner.
				if (!(error instanceof AcquisitionConflict)) {
					throw error;
				}
			}
		}
		throw new LocalRefusal("conflict");
	}
	createRoom(directory: string, name: string, policy: RoomPolicy, opening?: ConversationOpening): Promise<string> {
		return this.#share(
			"room",
			JSON.stringify(["createRoom", directory, name, policy]),
			() => createManagedRoom(this.#session, directory, name, policy, opening),
			opening?.signal,
		);
	}

	async direct(
		directory: string,
		peer: string,
		expectedRegistration?: string,
		opening?: ConversationOpening,
	): Promise<string | null> {
		const row = await this.#direct(directory, peer, expectedRegistration, opening);
		return row?.id ?? null;
	}
	#direct(directory: string, peer: string, registration?: string, opening?: ConversationOpening) {
		return this.#share(
			"direct",
			JSON.stringify([directory, peer, registration]),
			() => acquireDirect(this.#session, directory, peer, registration, opening),
			opening?.signal,
		);
	}
	async invite(room: RoomIntent, peer: string): Promise<void> {
		const direct = await this.#direct(room.directory, peer);
		if (direct == null) throw new LocalRefusal("invite-unsent");
		const selection = roomOffer(room, direct);
		const destination = await this.#share("invite", selection.key, async () => {
			await this.#session.whenReady(selection.ready, "invite-route-pending");
			await this.#command("offerRoom", [room.id, direct.id], selection.validate);
			return selection.destination;
		});
		if (!selection.accepts(destination)) throw new LocalRefusal("invite-selection-changed");
	}
	#share<K extends keyof GestureResults>(
		kind: K,
		identity: string,
		work: () => Promise<GestureResults[K]>,
		signal?: AbortSignal,
	): Promise<GestureResults[K]> {
		const key = kind + ":" + identity;
		// Only this method installs tasks, under the same kind that types their result.
		const previous = this.#gestures.get(key) as Gesture<GestureResults[K]> | undefined;
		if (previous != null) {
			if (!previous.signal?.aborted) return previous.task;
			// A new press waits for the cancelled attempt's cleanup. Only proved
			// non-admission or completed cleanup permits a fresh acquisition.
			return previous.task.then(() => this.#share(kind, identity, work, signal), (error: unknown) => {
				if (gaveUp(error)) {
					return this.#share(kind, identity, work, signal);
				}
				throw error;
			});
		}
		if (this.#held.stopped) return Promise.reject(new LocalRefusal("session-closed"));
		if (this.#gestures.size >= SESSION_CONTENT.limits.effects) {
			return Promise.reject(new LocalRefusal("busy"));
		}
		const started = Promise.withResolvers<GestureResults[K]>();
		const task = started.promise.finally(() => this.#gestures.delete(key));
		this.#gestures.set(key, { task, signal });
		// Install deduplication first, then capture the selected authority on the
		// press. Deferring work to a microtask would capture a later selection.
		try {
			started.resolve(work());
		} catch (error) {
			started.reject(error);
		}
		return task;
	}
	/** Send `name` and acquire its result, finishing over the next link when a
	 * loss ends the press after its commit. */
	run(name: string, args: string[] = [], validate?: (snapshot: WorkspaceSnapshot) => void): Promise<unknown> {
		const work = () => this.#command(name, args, validate);
		return gestureScope(name, args) == null ? work() : this.#share("action", JSON.stringify([name, args]), work);
	}
	#command(name: string, args: string[], validate?: (snapshot: WorkspaceSnapshot) => void): Promise<unknown> {
		const operation = crypto.randomUUID();
		return this.#session.press(
			operation,
			({ command }) => command(name, args, operation, validate),
			(command, after) => after.complete(command),
		);
	}
	async clear(): Promise<void> {
		await this.run("clearWorkspace");
	}
	async acquireLine(
		conversation: string,
		command: SessionOperation,
		after: Committed,
	): Promise<CompletedLine> {
		const target = retainedIntentConversation(command.request.originalIntent());
		invariant(target === conversation, "the line receipt belongs to another conversation");
		const completed = await after.complete(command);
		invariant(completed instanceof CompletedLine, "the receipt is not a posted line");
		return completed;
	}

	async replace(
		snapshot: WorkspaceSnapshot,
		releases: Coordinate[] = [],
		imports: { coordinate: Coordinate; uri: string }[] = [],
	): Promise<void> {
		await this.#held.acquire(
			sessionNotices.changingSession,
			"workspace-acquisition",
			(workspace) =>
				workspace.prepareAcquisition(
					snapshot.revision,
					JSON.stringify(imports),
					JSON.stringify(releases),
					JSON.stringify(snapshot.intent),
				),
			{ intent: JSON.stringify([snapshot.intent, releases, imports]) },
		);
	}
	async operations(
		original: Pick<WorkspaceIntent, "operators" | "operations">,
		replacement: Pick<WorkspaceIntent, "operators" | "operations">,
		imports: { coordinate: Coordinate; uri: string }[],
	): Promise<void> {
		await this.#held.acquire(sessionNotices.operationsInventory, "operations-acquisition", async (workspace) => {
			const result = await workspace.prepareOperationsAcquisition(
				JSON.stringify(imports),
				JSON.stringify(original),
				JSON.stringify(replacement),
			);
			if (result.status === "refused") throw new OperationsAcquisitionRefused(result.failures);
			return result;
		}, { intent: JSON.stringify([original, replacement, imports]) });
	}
	importState(raw: string, presentation = false): Promise<void> {
		// One gesture retains its original request after an uncertain reply.
		const id = "workspace-import";
		if (this.#importState != null) {
			if (this.#importState !== raw) {
				return Promise.reject(
					new LocalRefusal("import-in-progress"),
				);
			}
			return this.#importing ?? this.recoverAcquisition(id);
		}
		this.#importState = raw;
		return this.#importing = (async () => {
			const snapshot = await this.#session.candidateBeforeSending();
			await this.#held.acquire(
				sessionNotices.importingSession,
				id,
				(workspace) =>
					presentation
						? workspace.preparePresentationImport(raw)
						: workspace.prepareConfigurationImport(snapshot.revision, raw),
			);
		})().finally(() => {
			this.#importing = null;
			if (this.#held.held(id) == null) this.#importState = null;
		});
	}
	/** Take an invitation up. Settles to the room it became. */
	acceptInvitation(id: string): Promise<string> {
		return this.#share("room", JSON.stringify(["acceptInvitation", id]), () => this.#acceptInvitation(id));
	}
	async #acceptInvitation(id: string): Promise<string> {
		const offered = this.#session.current?.intent.invitations.find((row) => row.id === id);
		if (offered?.authority.role === "roomAccess") {
			// The session answers which room this is, because an invitation to a
			// room it already holds opens that room.
			const acquisition = `invited-room:${id}`;
			let opened: string | null = null;
			await this.#held.acquire(sessionNotices.changingSession, acquisition, async (workspace) => {
				const [request, room] = await workspace.prepareInvitedRoom(id);
				opened = room;
				return request;
			}, {
				completed: () => {
					this.#entered.set(acquisition, opened);
					return Promise.resolve();
				},
			});
			const room = this.#enteredBy(acquisition);
			if (room == null) throw new LocalRefusal("invitation-changed");
			return room;
		}
		const operation = crypto.randomUUID();
		await this.#session.press(
			operation,
			({ command }) => command("acceptInvitation", [id, fieldKey()], operation),
			(command, after) => after.complete(command),
		);
		return operation;
	}

	/** Take the arrival `page` holds into the conversation it names. `over` is
	 * the link `page` was read over: its handles travel that link's
	 * connection, so they are prepared only while it is current. */
	async receive(page: ActivityPage, over: Stamp): Promise<void> {
		const event = page.event;
		const incoming = event?.route ?? event?.authority;
		if (event == null || incoming == null) return;
		const id = `arrival:${page.cursor}`;
		if (this.#receivedArrival === id) {
			await this.#session.committed.readOr<unknown>(null, (reads) => reads.readNow());
			return;
		}
		if (this.#held.held(id) != null) return await this.recoverAcquisition(id);
		const snapshot = await this.#session.candidateBeforeSending();
		const conversation = conversationById(snapshot, event.target.id);
		if (conversation?.kind !== "direct") throw new LocalRefusal("conversation-gone");
		const { destination, source } = stageArrival(snapshot, conversation, event, id);
		await this.#held.acquire(
			sessionNotices.receivingDirect,
			id,
			() =>
				incoming.prepareAcquisition(
					snapshot.revision,
					JSON.stringify(destination),
					"[]",
					JSON.stringify(snapshot.intent),
					JSON.stringify({ role: "sessionAccess", key: source }),
				),
			{ over },
		);
	}
	roomLink(
		directory: string,
		uri: string,
		name: string,
		selection: { route: string; nick: JoinNicknameIntent; home: boolean },
		opening?: ConversationOpening,
	): Promise<string | null> {
		return this.#share(
			"link",
			JSON.stringify(["roomLink", directory, uri, name, selection]),
			() => this.#roomLink(directory, uri, name, selection, opening),
			opening?.signal,
		);
	}
	async #roomLink(
		directory: string,
		uri: string,
		name: string,
		selection: { route: string; nick: JoinNicknameIntent; home: boolean },
		opening?: ConversationOpening,
	): Promise<string | null> {
		const signal = opening?.signal;
		const acquisition = `room-link:${directory}`;
		const intent = JSON.stringify([uri, name, selection]);
		if (await this.#held.recoveredIfAborted(acquisition)) {
			return this.#roomLink(directory, uri, name, selection, opening);
		}
		const held = this.#held.held(acquisition);
		if (held != null) {
			if (held.intent !== intent) {
				throw new LocalRefusal("access-change-retained");
			}
			// A room link acquisition is made with its staged row's id as its
			// result, so a held one always names the row it opens.
			invariant(held.result != null, "this room link acquisition names no room");
			await this.recoverAcquisition(acquisition);
			return this.#enteredBy(acquisition);
		}
		const snapshot = await this.#session.candidateBeforeSending();
		const { id, source, imports } = stageRoomLink(snapshot, directory, uri, name, selection);
		// A link to a room this session already stands in becomes that room's
		// way in, and the staged row goes, so the row holding the link after the
		// commit is the one to show. A pre-existing room is not this opening's
		// to leave if it is abandoned.
		await this.#held.acquire(
			sessionNotices.openingRoomLink,
			acquisition,
			(workspace) =>
				workspace.prepareAcquisition(
					snapshot.revision,
					JSON.stringify(imports),
					"[]",
					JSON.stringify(snapshot.intent),
					JSON.stringify({ role: "sessionAccess", key: source }),
				),
			{
				intent,
				result: id,
				signal,
				// Over the next link when a loss ends it, so the commit's answer is
				// the room that holds `uri`, never a refusal of the read.
				completed: async (after) => {
					const read = await roomEnteredAfter(after, uri, id);
					// An unread session names no room: the id staged here may not
					// be a row if the session already stood in that room.
					this.#entered.set(acquisition, read?.id ?? null);
					if (read?.id === id) await opening?.acquired(id);
				},
			},
		);
		return this.#enteredBy(acquisition);
	}
	#enteredBy(acquisition: string): string | null {
		const entered = this.#entered.get(acquisition) ?? null;
		this.#entered.delete(acquisition);
		return entered;
	}
	/** The id of the room this session entered by exactly `uri`, or null, for a
	 * press that has sent nothing: the read waits for the link. */
	async roomEnteredBy(uri: string): Promise<string | null> {
		return await roomEntered(
			this.#session.current,
			(coordinate) => this.#session.request((workspace) => workspace.custodyRecipe(coordinate)),
			uri,
		);
	}
	stop(): void {
		this.#held.stop();
	}
	async close(): Promise<void> {
		this.stop();
		await Promise.allSettled(Array.from(this.#gestures.values(), (row) => row.task));
		await this.#held.close();
	}
}
