// A small client for the rooms chat, built on glowcap actors.
//
// This layer knows about OCapN, and on the connection API it is barely a
// layer: connect, fetch the directory by name, ask it to open or enter a room
// (which hands back an entrance reference), spawn an inbox the room can call
// back, subscribe by handing it that capability, and surface the room's
// callbacks as a stream. Everything above it, the terminal client and the web
// UI, reads like an app and not like a protocol.
//
//   const dir = await Directory.connect("127.0.0.1:9099", dial);
//   const room = await Room.subscribe(dir.session, await dir.enter("general"), "alice");
//   room.say("hello");
//   for await (const msg of room.messages) console.log(msg.from, msg.text);
//   await room.leave();   // drop this room (keeps the connection)
//   await dir.close();    // end the session
//
// `Directory.open` and `enter` mirror the wire one-to-one and are strict: each
// errors on the wrong precondition. The "enter, opening it if new" behavior is
// a CLI convenience and lives in the apps (`enter_room.ts`). The room name is
// the directory's lookup key. The entrance is the capability the directory
// returns, and the subscription answer carries the live membership.

import { Ref, retainCleanupFailures, retainSecondaryFailure } from "@glowcap/runtime";
import type { Session } from "@glowcap/runtime";
import {
	type Attachment,
	type AttachmentSource,
	beginUpload,
	discardUpload,
	fetchBlob,
	fillUpload,
	postStagedFiles,
} from "../attachment.ts";
import { AWAY, HISTORY, LEAVE, POST, SET_SUBJECT, SUBSCRIBE } from "../protocol.ts";
import { RoomLinks } from "./links.ts";
import { type LineAct, type LinePlace, readRowParts } from "./thread_line.ts";
import type { RoomAuthorityChange } from "./authority.ts";
import { readMembershipAnswer, type RoomMembershipKind } from "./membership.ts";
import { RoomMessageStream } from "./message_stream.ts";
import { settleCapabilityCleanup } from "../capability_cleanup.ts";
import { roomInboxBehavior } from "./inbox.ts";
import { answerWithin } from "../deadline.ts";
import { REQUEST_TIMEOUT_MS } from "../limits.ts";
import type { RoomPolicy } from "./policy.ts";
import { roomPolicy } from "./entrance.ts";

// The client's public names are reachable through this module. This file owns
// Room, and the exports module owns its sibling clients.
export * from "./client_exports.ts";

import { ask } from "../ask.ts";
import { PostedLine, postedLineResult } from "../posted_line.ts";
import type { Message } from "./message.ts";
import { type Subject, subjectRefusal } from "./subject.ts";

interface RoomSubscribeOptions {
	readonly onTyping?: (from: string, on: boolean) => void;
	readonly voucher?: Uint8Array;
	readonly onAuthorityChanged?: (room: Room, change: RoomAuthorityChange) => void;
	readonly onPolicyChanged?: (room: Room, policy: RoomPolicy) => void;
}

/** One kept line of a room, with where it was said and the act it performs
 * when it has them. */
export interface HistoryRow {
	readonly id: number;
	readonly from: string;
	readonly text: string;
	readonly at: number;
	readonly place?: LinePlace;
	readonly act?: LineAct;
}

/** A membership in a chat room. Get one with `Room.subscribe`, read
 * `messages`, call `say`, and `leave` when you are done. */
export class Room {
	#session: Session;
	#room: Ref;
	#membership: Ref | null = null;
	#membershipKind: RoomMembershipKind = "participant";
	#inbox: Ref | null = null;
	readonly #messageStream: RoomMessageStream;
	/** The authority to say what the room is about, when it offered one. */
	#subject: Ref | null = null;
	/** The authority to put files in this room, when it offered one: what
	 * `attach` and `postFiles` go to. A room that cannot hold bytes offers
	 * none, and so does an observer seat. */
	#files: Ref | null = null;
	readonly #links: RoomLinks;
	/** What subscribe's arrival said about this occupancy, when it said so. */
	#listed: boolean | undefined;
	#arrivalSettled = false;
	#arrivalFailure: Error | null = null;
	#arrival: Promise<void>;
	#resolveArrival: () => void = () => {};
	#retired = false;
	#leavePromise: Promise<void> | null = null;

	/** The lines the room sends you, in order, as an async stream. The stream ends
	 * when you `leave` or the room hangs up. */
	readonly messages: ReadableStream<Message>;

	private constructor(session: Session, room: Ref) {
		this.#session = session;
		this.#room = room;
		this.#links = new RoomLinks(session, room);
		this.#messageStream = new RoomMessageStream((message) => {
			for (const attachment of message.attachments) {
				settleCapabilityCleanup(
					"unread room file capability release failed",
					() => session.release(attachment.blob),
				);
			}
		});
		this.#arrival = new Promise((resolve) => {
			this.#resolveArrival = resolve;
		});
		this.messages = this.#messageStream.readable;
	}

	/** Subscribe to a room you already hold a reference to, on an open connection.
	 * Publishes the inbox, hands the room that capability, and surfaces the
	 * room's callbacks on `messages`. `onTyping`, if given, fires with each
	 * other member's ephemeral typing flag and expires nothing. A caller that
	 * shows a start drops it after `TYPING_CLEAR_MS` with no repeat, and at a
	 * line from that member or that member leaving, because neither sends an
	 * off. Those signals never reach `messages`. */
	static async subscribe(
		session: Session,
		roomRef: Ref,
		nick: string,
		options: RoomSubscribeOptions = {},
	): Promise<Room> {
		const self = new Room(session, roomRef);

		// The room calls this back with every line; surface it on `messages`. A system
		// line may carry a structured presence change after its text.
		const inbox = session.spawn(roomInboxBehavior(session, {
			typing: (from, on) => options.onTyping?.(from, on),
			listed: (listed) => self.#listed = listed,
			line: (message) => self.#messageStream.push(message),
			arrived: () => self.#arrive(),
			ended: () => self.#endStream(),
			authorityChanged: (change) => {
				self.#links.forget(change);
				options.onAuthorityChanged?.(self, change);
			},
			authorityStatus: () => {},
			policyChanged: (policy) => options.onPolicyChanged?.(self, policy),
		}));
		// The membership owns this local occurrence until leave or replacement.
		// The room owns the wire occurrence it adopted independently.
		self.#inbox = inbox;

		// The session owner reports why a shared connection ended. Each room only
		// ends its own stream, so one connection loss does not print once per room.
		const endStream = () => self.#endStream();
		void session.serve().then(endStream, endStream);

		// Subscribe, handing the room a capability to our inbox. The answer carries
		// the membership seat, kind, and optional subject facet. The room delivers
		// the welcome and roster as `notify` calls. A rejected claim (for example, a
		// taken nickname) propagates, and the connection stays open: the directory
		// owns it, and the caller may try another room or close the session itself.
		// The subject facet is optional, and holding one is the question a client asks
		// instead of inferring authority from a role or protocol version.
		// The join token names this join, so a leave through the entrance ends
		// only the seat it took. The voucher rides only when the caller has one to
		// present. A subscribe arriving on a connection that is not the name's
		// registrar proves itself with it, and every other subscribe needs nothing.
		const join = crypto.randomUUID();
		try {
			const answer = await ask(
				session,
				roomRef,
				SUBSCRIBE,
				options.voucher === undefined ? [nick, inbox, join] : [nick, inbox, join, options.voucher],
				`the room did not answer ${nick} joining`,
			);
			const membership = readMembershipAnswer(session, answer);
			self.#membership = membership.seat;
			self.#membershipKind = membership.kind;
			self.#subject = membership.subject;
			self.#files = membership.files;
			await answerWithin(self.#arrival, `the room did not announce ${nick} arriving`, REQUEST_TIMEOUT_MS);
			if (self.#arrivalFailure !== null) throw self.#arrivalFailure;
			return self;
		} catch (error) {
			self.#endStream();
			const cleanup = self.#releaseMembershipRefs();
			if (cleanup !== null) retainSecondaryFailure(error, cleanup);
			throw error;
		}
	}

	/** A durable authority to this room: the string somebody else can redeem to
	 * be in it. Its Host authors the location and authority together.
	 *
	 * An ordinary room reference returns an existing link. Creating or reissuing
	 * one requires the separate room manager capability retained by this client.
	 * What comes back is data, so it travels over any channel, including one
	 * this application knows nothing about. Whoever holds the string can redeem
	 * it and pass it on.
	 *
	 * It works for a private room as it does for a public one. A private room's
	 * durable name is its unguessable key, not its label, so nothing about what
	 * the room is called is in the link, and nothing about the link is guessable
	 * from the label.
	 *
	 * Asking makes the room durable, which is a cost as well as a feature: the
	 * server records the room's durable name for good, against a bounded
	 * registry. Ask for one when an invitation must outlive its sessions. The
	 * ordinary hand-over is the room itself (`handRoom`), which costs the server
	 * nothing. A link preserves the room's identity, not its history policy.
	 * Retention is the Rooms operator's choice. */
	async link(): Promise<string> {
		return await this.#links.link();
	}

	policy(): Promise<RoomPolicy> {
		return roomPolicy(this.#session, this.#room);
	}

	/** The reference this room is, for handing on.
	 *
	 * Holding it puts you in reach of the room, so passing it to somebody
	 * invites them. The runtime carries it across sessions as a handoff, and
	 * nothing is asked of the room or the directory. */
	get reference(): Ref {
		return this.#room;
	}

	/** Whether this occupancy is a directory name, when subscribe said so.
	 *
	 * Undefined against a room that did not state it, such as an older room or
	 * one that is not this protocol. `/join` of a locator seats from this
	 * instead of asking a method first. */
	get listed(): boolean | undefined {
		return this.#listed;
	}

	get membershipKind(): RoomMembershipKind {
		return this.#membershipKind;
	}

	/** Say this membership has stepped away, or `""` to say it is back.
	 *
	 * Nobody hands this over. A member's standing is theirs to state, and the
	 * room writes it against the membership that called. */
	async away(reason: string): Promise<void> {
		await ask(this.#session, this.#membershipRef(), AWAY, [reason], "the membership did not answer stepping away");
	}

	async takeManager(managerLink: string): Promise<void> {
		await this.#links.takeManager(managerLink);
	}

	get roomLink(): string | null {
		return this.#links.roomLink;
	}

	get managerLink(): string | null {
		return this.#links.managerLink;
	}

	/** Say what the room is about, for everyone in it and everyone who arrives
	 * after. The empty subject takes it down. A link is shared with everyone
	 * who can read the room, so what holding it grants is its host's decision.
	 *
	 * Throws when this membership holds no subject facet, or when the subject
	 * breaks the room's rules, before anything is sent. A room that does not
	 * offer a facet leaves the membership in that state. */
	async setSubject(subject: Subject): Promise<void> {
		if (this.#subject === null) throw new Error("this room did not offer a subject to set");
		const refusal = subjectRefusal(subject.description, subject.link);
		if (refusal !== null) throw new Error(refusal);
		const args = subject.link === undefined ? [subject.description] : [subject.description, subject.link];
		await ask(this.#session, this.#subject, SET_SUBJECT, args, "the room did not answer setting its subject");
	}

	/** What the room kept of its own conversation, oldest first, when this
	 * server keeps history at all. A server that keeps none refuses the optional
	 * verb. Callers can therefore tell unavailable retention from an enabled
	 * room whose retained tail is empty. With no word these are the main
	 * stream's lines. With a thread's word they are that thread's. */
	async history(word?: string): Promise<HistoryRow[]> {
		const raw = await ask(
			this.#session,
			this.#membershipRef(),
			HISTORY,
			word == null ? [] : [word],
			"the membership did not answer its history",
		);
		if (!Array.isArray(raw)) return [];
		const lines: HistoryRow[] = [];
		for (const row of raw) {
			if (!Array.isArray(row)) continue;
			const from = typeof row[0] === "string" ? row[0] : "";
			const text = typeof row[1] === "string" ? row[1] : "";
			const at = typeof row[2] === "bigint" ? Number(row[2]) : typeof row[2] === "number" ? row[2] : 0;
			const id = typeof row[5] === "bigint" ? Number(row[5]) : typeof row[5] === "number" ? row[5] : 0;
			// A row without an id is no line.
			if (from !== "" && Number.isSafeInteger(id) && id > 0) {
				lines.push({ id, from, text, at, ...readRowParts(row[6], row[7]) });
			}
		}
		return lines;
	}

	/** Say a line to everyone in the room. */
	async say(text: string): Promise<PostedLine | null> {
		const line = await ask(
			this.#session,
			this.#membershipRef(),
			POST,
			[text],
			"the membership did not answer the line",
		);
		// A room that answers with a reference will let this line be changed or
		// taken back. A room may accept the line without granting that authority,
		// so absence is an explicit result and not a failure.
		return postedLineResult(this.#session, line);
	}

	/** Stage a file into the message being written and return the capability
	 * that holds it: post first, then fill it, or `discard` before posting.
	 *
	 * The room holds the bytes, so a posted file stays viewable after this
	 * client closes, and a client nothing on the network can dial, such as a
	 * browser tab, can post one at all. */
	stage(source: AttachmentSource): Promise<Ref> {
		return beginUpload(this.#session, this.#filesRef(), source);
	}

	/** Drive an admitted upload. Separate from `stage` so a message can become
	 * visible before its independently progressing files finish. */
	upload(
		upload: Ref,
		source: AttachmentSource,
		onProgress?: (sent: number) => void,
		signal?: AbortSignal,
	): Promise<void> {
		return fillUpload(this.#session, upload, source, onProgress, signal);
	}

	/** Take one staged file back out of the message. */
	discard(upload: Ref): Promise<unknown> {
		return discardUpload(this.#session, upload);
	}

	/** Send everything staged on this connection as one message, captioned
	 * with `text`, and answer the line it made.
	 *
	 * A room that answers with a reference will let this file line be captioned
	 * again, have its files changed, or be taken back. A room may grant no such
	 * authority, and absence is returned as `say` returns it. */
	async postFiles(text = ""): Promise<PostedLine | null> {
		const line = await postStagedFiles(this.#session, this.#filesRef(), text);
		return postedLineResult(this.#session, line);
	}

	/** Stage one file and post it on its own, the shape a terminal client
	 * wants: there is no composer to hold it in between. */
	async attach(source: AttachmentSource, text = "", onProgress?: (sent: number) => void): Promise<void> {
		const upload = await this.stage(source);
		try {
			await this.postFiles(text);
			await this.upload(upload, source, onProgress);
		} catch (error) {
			await retainCleanupFailures(error, [async () => {
				await this.discard(upload);
			}]);
			throw error;
		}
	}

	/** Pull a posted file's bytes through the capability its line carried. */
	fetch(attachment: Attachment, onProgress?: (got: number) => void): Promise<Uint8Array> {
		return fetchBlob(this.#session, attachment, onProgress);
	}

	/** Give back a file capability this member no longer needs. */
	release(attachment: Attachment): void {
		this.#session.release(attachment.blob);
	}

	/** Leave this room: drop the membership and end the `messages` stream
	 * without closing the connection, so the same connection can enter another
	 * room. Close the session itself with `Directory.close`. */
	leave(): Promise<void> {
		if (this.#leavePromise !== null) return this.#leavePromise;
		if (this.#retired) return Promise.resolve();
		this.#retired = true;
		this.#leavePromise = this.#leave();
		return this.#leavePromise;
	}

	async #leave(): Promise<void> {
		let failure: unknown | null = null;
		try {
			// Bounded like every other request. The cleanup below is in the
			// `finally`, so a room that stays connected and never answers the
			// goodbye would hold this membership's references and its stream for
			// the life of the tab. Leaving is something this side does, and
			// telling the room is a courtesy that must not hold the leave hostage.
			await answerWithin(
				this.#session.send(this.#membershipRef(), LEAVE, []),
				"the room did not answer the goodbye",
				REQUEST_TIMEOUT_MS,
			);
		} catch (error) {
			failure = error;
		} finally {
			const cleanup = this.#releaseMembershipRefs();
			if (cleanup !== null) {
				failure = failure === null ? cleanup : retainSecondaryFailure(failure, cleanup);
			}
			this.#endStream();
		}
		if (failure !== null) throw failure;
	}

	#releaseMembershipRefs(): unknown | null {
		let failure: unknown | null = null;
		const release = (field: "#inbox" | "#subject" | "#files" | "#membership", ref: Ref | null) => {
			if (ref === null) return;
			try {
				this.#session.release(ref);
				if (field === "#inbox") this.#inbox = null;
				else if (field === "#subject") this.#subject = null;
				else if (field === "#files") this.#files = null;
				else this.#membership = null;
			} catch (error) {
				failure = failure === null ? error : retainSecondaryFailure(failure, error);
			}
		};
		release("#inbox", this.#inbox);
		release("#subject", this.#subject);
		release("#files", this.#files);
		release("#membership", this.#membership);
		return failure;
	}

	#membershipRef(): Ref {
		if (this.#membership === null) throw new Error("this room membership has ended");
		return this.#membership;
	}

	#filesRef(): Ref {
		this.#membershipRef();
		if (this.#files === null) throw new Error("this room does not carry files");
		return this.#files;
	}

	#endStream(): void {
		this.#finishArrival(new Error("the room session ended before the membership arrived"));
		this.#messageStream.close();
	}

	#arrive(): void {
		this.#finishArrival(null);
	}

	#finishArrival(failure: Error | null): void {
		if (this.#arrivalSettled) return;
		this.#arrivalSettled = true;
		this.#arrivalFailure = failure;
		this.#resolveArrival();
	}
}
