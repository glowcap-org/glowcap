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

import { Ref, retainSecondaryFailure } from "@glowcap/runtime";
import type { Session } from "@glowcap/runtime";
import { type Attachment } from "../../attachment.ts";
import { LEAVE, POST, SET_SUBJECT, SUBSCRIBE } from "../../protocol.ts";
import { RoomLinks } from "./links.ts";
import { readMembershipAnswer } from "./membership.ts";
import { RoomMessageStream } from "./message_stream.ts";
import { settleCapabilityCleanup } from "../capability_cleanup.ts";
import { roomInboxBehavior } from "./inbox.ts";
import { answerWithin } from "../deadline.ts";
import { REQUEST_TIMEOUT_MS } from "../../generated/application_data.ts";

// The client's public names are reachable through this module.
export { Directory } from "../directory.ts";
export { readRoomEvent, type RoomEvent, type RoomInfo, type RoomPage } from "../../directory_publications.ts";
export { DirectMessage } from "../direct_message.ts";
export { DirectoryPeering, type DurableRoom, RoomPublication } from "../peering.ts";
export { PostedLine } from "../posted_line.ts";
export { RoomManager } from "./manager.ts";
export {
	type Message,
	readCarries,
	readLineBytes,
	readLineChange,
	readLineId,
	readListed,
	readPresence,
	readRoomFacts,
	readSubject,
	type RoomCarries,
	type RoomFacts,
	roomRecordAt,
} from "../../room/message.ts";
export { isSubjectEmpty, type Subject, subject, subjectRefusal, SubjectSchema } from "../../room/subject.ts";

import { ask, askWithCapabilities } from "../ask.ts";
import { PostedLine, postedLineResult } from "../posted_line.ts";
import type { Message } from "../../room/message.ts";
import { type Subject, subjectRefusal } from "../../room/subject.ts";

/** A membership in a chat room. Get one with `Room.subscribe`, read
 * `messages`, call `say`, and `leave` when you are done. */
export class Room {
	#session: Session;
	#room: Ref;
	#membership: Ref | null = null;
	#inbox: Ref | null = null;
	readonly #messageStream: RoomMessageStream;
	/** The authority to say what the room is about, when it offered one. */
	#subject: Ref | null = null;
	/** The authority to put files in this room, when it offered one. This client
	 * posts none, so it holds the reference only to give it back. */
	#files: Ref | null = null;
	readonly #links: RoomLinks;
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
	 * room's lines on `messages`. */
	static async subscribe(
		session: Session,
		roomRef: Ref,
		nick: string,
	): Promise<Room> {
		const self = new Room(session, roomRef);

		// The room calls this back with every line; surface it on `messages`. A system
		// line may carry a structured presence change after its text.
		const inbox = session.spawn(roomInboxBehavior(session, {
			line: (message) => self.#messageStream.push(message),
			arrived: () => self.#arrive(),
			ended: () => self.#endStream(),
			authorityChanged: (change) => self.#links.forget(change),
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
		try {
			const answer = await askWithCapabilities(
				session,
				roomRef,
				SUBSCRIBE,
				[nick, inbox],
				`the room did not answer ${nick} joining`,
			);
			const membership = readMembershipAnswer(session, answer);
			self.#membership = membership.seat;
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
	 * registry. Ask for one when an invitation must outlive its sessions. A link preserves the room's identity, not its history policy.
	 * Retention is the Rooms operator's choice. */
	async link(): Promise<string> {
		return await this.#links.link();
	}

	/** The reference this room is, for handing on.
	 *
	 * Holding it puts you in reach of the room, so passing it to somebody
	 * invites them. The runtime carries it across sessions as a handoff, and
	 * nothing is asked of the room or the directory. */
	get reference(): Ref {
		return this.#room;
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

	/** Say a line to everyone in the room. */
	async say(text: string): Promise<PostedLine | null> {
		const line = await askWithCapabilities(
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
			await ask(this.#session, this.#membershipRef(), LEAVE, [], "the room did not answer the goodbye");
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
