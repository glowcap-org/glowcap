// Conversation, message, and invitation state for the Rooms presentation model.

import type { DirId } from "../../rust/directory_id.ts";
import type { RoomMemberState } from "../../../../lib/room/presence.ts";
import type { RoomCarries, RoomFacts } from "../../../../lib/room/message.ts";
import type { RoomFeature } from "../../../../lib/protocol.ts";
import type { RoomMembershipKind } from "../../../../lib/room/membership.ts";
import type { RoomPolicy } from "../../../../lib/room/policy.ts";
import type { ArchiveCoordinates, LineLink } from "../../../../lib/archive/record.ts";
import type { LineAct, LinePlace } from "../../../../lib/room/thread_line.ts";
import type { Subject } from "../../../../lib/room/subject.ts";

/** What the page knows about a line it sent: still on its way, definitely
 * nowhere, or somewhere nobody can yet confirm. "unconfirmed" is the runtime's
 * `delivery-uncertain` evidence: the send may have reached the other side, so
 * it is drawn as unsent, and sending it again warns when it could post twice. */
export type SendState = "sending" | "failed" | "unconfirmed";

export function isUnsent(state: SendState | undefined): boolean {
	return state === "failed" || state === "unconfirmed";
}

/** Whether this page holds a line that was not sent, to send afresh or drop.
 * One whose receipt is still held is settled by that receipt first. */
export function holdsUnsent(item: { unsent?: unknown; operation?: string; state?: SendState }): boolean {
	return item.unsent != null && item.operation == null && isUnsent(item.state);
}

/** Whether a line that was not sent can be dropped from the log: one held
 * here, or one whose words went back to the composer. */
export function discardable(
	item: { unsent?: unknown; operation?: string; state?: SendState },
): boolean {
	return holdsUnsent(item) ||
		(item.state === "failed" && item.unsent == null && item.operation == null);
}

export interface AttachmentView {
	id: number;
	name: string;
	mime: string;
	size: number;
	width?: number;
	height?: number;
	/** The file's own bytes, which a reader saves. */
	url?: string;
	/** For an SVG, the PNG drawn from `url` that an `<img>` shows. */
	picture?: SvgPicture;
	preview?: "pending" | "deferred";
	got?: number;
	error?: string;
	lost?: boolean;
	/** Content identity for archive reconciliation, independent of file metadata. */
	archiveDigest?: string;
}

export type ViewerDirection = "previous" | "next";

export type SysAudience = "here" | "shared";

/** What a chat line carries in its text besides words: a `/me` action or a
 * `/notice`, read once where the line enters the store. The log draws from
 * this field, so a line with nothing carried has no field. */
export interface LineCarried {
	readonly kind: "action" | "notice";
	readonly text: string;
}

export type Item =
	| {
		kind: "chat";
		id: number;
		from: string;
		text: string;
		mine: boolean;
		at: number;
		state?: SendState;
		/** The session's send still owns its original receipt. An echo alone does
		 * not settle upload completion or confirm its result acquisition. */
		awaitingReceipt?: boolean;
		/** The existing session receipt for this submitted line. Recovery uses
		 * this scalar identity even after the composer accepts a newer draft. */
		operation?: string;
		/** Correlation survives receipt retirement until the echo names the line.
		 * Shares the existing <=128-unit operation string; never resend authority. */
		correlation?: string;
		/** What sends this line again while its outcome is not confirmed.
		 * Only a room message with no files has one. */
		again?: SendAgain;
		/** What this line was to send, files and all, while the line is the only
		 * place that holds it: it was not sent, and words typed since hold the
		 * composer. The line sends it afresh, or the reader discards it. */
		unsent?: {
			readonly draft: import("../store.ts").Draft;
			readonly submitted: SubmittedLine;
		};
		/** Why it was not sent, while its state is failed. */
		sendFailure?: string;
		/** The action or notice this line's text carries, stamped by the store
		 * when the line is made or its text changes. */
		carried?: LineCarried;
		/** The id assigned by the current live room generation. Retired when that
		 * membership ends. Retained text is not authority for a later generation. */
		lineId?: number;
		history?: ArchiveCoordinates;
		/** Materialized from a saved history read, rather than delivered live. */
		restored?: true;
		/** Source conversation order for history reconciliation. Unlike archive
		 * coordinates, this field is ordering authority rather than identity. */
		order?: number;
		edited?: boolean;
		withdrawn?: boolean;
		pendingEdit?: { operation: string; text: string };
		editFailure?: string;
		withdrawal?: string;
		withdrawalFailure?: string;
		held?: boolean;
		attachments?: readonly AttachmentView[];
		previewUrls?: readonly string[];
		/** The kind and link of each live object the line links, as its session or
		 * archive said them. Absent when it links none. */
		links?: readonly LineLink[];
		/** Where the room said the line. Absent for the main stream. */
		place?: LinePlace;
		/** The act the line performs in its thread, as the room said it. */
		act?: LineAct;
		/** A direct line's number in its author's workspace. Absent for a room
		 * line and for a direct line whose author sent none. */
		number?: number;
	}
	| {
		kind: "sys";
		id: number;
		text: string;
		at: number;
		audience: SysAudience;
		presence?: {
			details?: string;
			replayed: boolean;
		};
		/** The session's own history boundary has stable semantic identity while
		 * its keeper attribution changes after each authoritative archive read. */
		historyBoundary?: "session";
		archiveSection?: Pick<ArchiveCoordinates, "source" | "generation">;
	};

export type ChatItem = Extract<Item, { kind: "chat" }>;

/** A line's links as an item keeps them: exactly as its session or archive
 * said them, and absent when the line links none. */
export function keptLinks(links: readonly LineLink[]): readonly LineLink[] | undefined {
	return links.length === 0 ? undefined : links;
}

export function silencedByIgnore(item: Item, ignored: ReadonlySet<string>): boolean {
	if (item.kind === "sys") return false;
	return silencedFrom(item.from, item.kind === "chat" && item.mine, ignored);
}

export function silencedFrom(from: string, mine: boolean, ignored: ReadonlySet<string>): boolean {
	return !mine && ignored.has(from.toLowerCase());
}

export type Unread =
	| { kind: "caught-up" }
	| { kind: "rule-only"; from: number }
	| { kind: "unread"; count: number; from: number };

/** Shared empty log, so a conversation with nothing said and a missing row
 * compare equal by identity rather than allocating an array per read. */
export const NO_HISTORY: readonly Item[] = [];

/** Shared caught-up mark, for the same reason. */
export const CAUGHT_UP: Unread = { kind: "caught-up" };

interface ConvBase {
	/** What the reader sees: a room's name, or a DM peer's nick. */
	id: string;
	/** This tab's map key. Distinct from `id` (display). A room or DM also has a
	 * durable `persistId`. A directory conversation does not. */
	key: string;
	dir: DirId;
}

export function membersHere(members: ReadonlyMap<string, RoomMemberState>): number {
	let here = 0;
	for (const standing of members.values()) if (standing.online) here++;
	return here;
}

/** The members who watch `room`, whom it counts and never lists.
 * The count belongs to the membership that heard it, as a roster does. */
export function watchingHere(room: RoomConv): number {
	return room.membership.state === "joined" ? room.watching ?? 0 : 0;
}

/** Everyone in `room`: the `members` its roster names, and those it only counts. */
export function peopleHere(room: RoomConv, members: ReadonlyMap<string, RoomMemberState>): number {
	return membersHere(members) + watchingHere(room);
}

/** The roster a reader was last shown, and the room it was for. */
export type RosterShown = { key: string | null; names: ReadonlySet<string> };

/** Which rows of a roster are new to a reader who is watching it, by where
 * they stand in `names`. Opening a room and receiving its first roster
 * both establish a baseline. After that, each new row is somebody who arrived. */
export function arrivals(was: RosterShown, key: string | null, names: readonly string[]): number[] {
	if (key == null || was.key !== key || was.names.size === 0) return [];
	return names.flatMap((name, at) => was.names.has(name) ? [] : [at]);
}

export function awayByPeer(
	convs: ReadonlyMap<string, Conv>,
	members: ReadonlyMap<string, ReadonlyMap<string, RoomMemberState>>,
): ReadonlyMap<DirId, ReadonlyMap<string, string | null>> {
	const dirs = new Map<DirId, Map<string, string | null>>();
	for (const conv of convs.values()) {
		if (conv.type !== "room") continue;
		let words = dirs.get(conv.dir);
		if (words == null) {
			words = new Map();
			dirs.set(conv.dir, words);
		}
		for (const [member, standing] of members.get(conv.key) ?? []) {
			if (!standing.online) continue;
			const name = member.toLowerCase();
			if (standing.away === "") words.set(name, null);
			else if (!words.has(name)) words.set(name, standing.away);
		}
	}
	return dirs;
}

let awayWordsFor: {
	convs: ReadonlyMap<string, Conv>;
	members: ReadonlyMap<string, ReadonlyMap<string, RoomMemberState>>;
	words: ReadonlyMap<DirId, ReadonlyMap<string, string | null>>;
} | null = null;

/** `awayByPeer`, kept for the last pair of maps it was given. Presence replaces
 * `members` and a conversation change replaces `convs`, so every reader of the
 * same store state shares one walk, and a selector that asks per store change
 * pays two comparisons when neither moved. */
export function awayWords(
	convs: ReadonlyMap<string, Conv>,
	members: ReadonlyMap<string, ReadonlyMap<string, RoomMemberState>>,
): ReadonlyMap<DirId, ReadonlyMap<string, string | null>> {
	if (awayWordsFor == null || awayWordsFor.convs !== convs || awayWordsFor.members !== members) {
		awayWordsFor = { convs, members, words: awayByPeer(convs, members) };
	}
	return awayWordsFor.words;
}

export function awayOf(
	words: ReadonlyMap<DirId, ReadonlyMap<string, string | null>>,
	dir: DirId,
	name: string,
): string | null {
	return words.get(dir)?.get(name.toLowerCase()) ?? null;
}

/** The workspace coordinate of one joined seat. A new seat is a new object, so
 * what was read under the last one is not taken for this one's. */
export type RoomSeat = {
	readonly key: string;
	/** Whether it was taken to watch, off the room's roster. */
	readonly watching: boolean;
};

/** Whether this tab is in a room. `setRoomMembership` moves it. */
export type RoomMembership =
	/** Rooms is going into it by itself, now or once its directory answers. */
	| {
		readonly state: "joining";
		/** The reader asked only to watch it. */
		readonly watching?: boolean;
	}
	| {
		readonly state: "joined";
		readonly seat?: RoomSeat;
		/** Why the join this watcher asked for was refused. They still watch. */
		readonly refused?: { readonly issue: string; readonly code: string };
	}
	| {
		readonly state: "unavailable";
		/** Why, in words for the reader, or "" when nothing said. */
		readonly issue: string;
		/** Set when the join ended for a reason no wait clears, so its reader
		 * acts next: the failure's code, or "" for one without a code. */
		readonly stopped?: string;
	};

/** One conversation this tab can show. The saved workspace says `kind: "direct"`
 * for the same row this union calls `type: "dm"`. A directory conversation is
 * this tab's view of a held directory, not a workspace row, and has no
 * `persistId`: session commands cannot name it. */
export type Conv =
	| (ConvBase & {
		type: "room";
		/** The workspace row's id. Session commands name this. */
		persistId: string;
		audience?: readonly string[];
		membership: RoomMembership;
		threadPublicationsRevision?: number;
		publicationId?: string;
		lineBytes?: number;
		/** See `watchingHere`. */
		watching?: number;
		/** What the room says it is about. Absent when it has none. */
		subject?: Subject;
		/** What the bridge behind this room calls its own, when one said so: the
		 * prefix its foreign members' names carry, and the badge and sentence for
		 * one of them. Absent in an ordinary room, which is most of them. */
		bridge?: BridgeFacts;
		/** What this room keeps or relays of a message beyond its text and
		 * files, when it said: link previews, the typing signal. Absent until
		 * the room states it, and every control stays while it is. What a
		 * member can *do* is not here: that is what they hold, in `grants`. */
		carries?: RoomCarries;
		earlierHistory: "unasked" | "loading" | "empty" | "shown" | "unavailable";
		grants: ReadonlySet<string>;
		membershipKind: RoomMembershipKind;
		policy: RoomPolicy;
		/** Whether the saved row still holds a way into the room. Revoking its
		 * link takes that away and leaves the seat, so whoever is in stays in. */
		entrance: boolean;
		/** Private or source-owned, not "this tab is presently in the room". */
		held: boolean;
		/** Whether the room's directory has told this page its policy, which
		 * only `setRoomPolicy` records. Until then `policy` and `held` are the
		 * defaults the page started the room with, not the room's word. */
		policyHeard: boolean;
		/** The keys the Rust application keeps this session's room entry link,
		 * room manager, and room moderator under, never the sturdyref itself.
		 *
		 * A key says that an authority is held and tells one from another. It
		 * opens nothing. The bearer string stays in the Rust session, and a
		 * control that copies it asks there at press time (`session/custody_reads.ts`),
		 * so a rail row subscribed to this map is never handed a secret it does
		 * not draw. */
		linkToken?: string;
		managerToken?: string;
		stewardToken?: string;
		standing: string | null;
		/** A standing command still owns this room's mutation scope. */
		standingPending: boolean;
	})
	| (ConvBase & {
		type: "dm";
		/** The workspace row's id. Session commands name this. */
		persistId: string;
		peerRegistrationId: string;
		/** The reader's own name here. It is the one the two were introduced
		 * under, and outlasts the directory taking that name back. */
		nick: string;
		line: DmLine;
	})
	| (ConvBase & { type: "directory" });

/** One reconnect press, shared by the banner and the composer. */
export type ReconnectAttempt = { readonly busy: boolean; readonly why: string };
/** Where a direct line stands. */
export type DmLine =
	/** Not open yet. The first message asks for the introduction. */
	| { readonly state: "introducing" }
	| { readonly state: "live" }
	/** The line ended, and waits for the reader's Reconnect. */
	| { readonly state: "closed"; readonly attempt?: ReconnectAttempt }
	/** The session could not tell whether the line opened, and waits for the
	 * same press (`supervisionReport`). `saved` is what the workspace says of
	 * the line meanwhile, which it goes back to once the doubt clears. */
	| { readonly state: "uncertain"; readonly saved: "introducing" | "live"; readonly attempt?: ReconnectAttempt };
export type RoomConv = Extract<Conv, { type: "room" }>;
export type DmConv = Extract<Conv, { type: "dm" }>;

/** The seat this tab holds in `room`, if any. */
export function roomSeat({ membership }: RoomConv): RoomSeat | undefined {
	return membership.state === "joined" ? membership.seat : undefined;
}
/** Why this tab is out of `room`, or "" when nothing said. */
export function roomIssue({ membership }: RoomConv): string {
	return membership.state === "unavailable" ? membership.issue : "";
}
/** Why the last join of `room` was refused to someone who still watches it. */
export function watcherRefused({ membership }: RoomConv): string {
	return membership.state === "joined" ? membership.refused?.issue ?? "" : "";
}
/** The code that ended the join of `room` until its reader acts. */
export function joinStop({ membership }: RoomConv): string | undefined {
	return membership.state === "unavailable" ? membership.stopped : undefined;
}
/** The code the last join of `room` was refused with, whether that left its
 * reader outside or still watching. */
export function joinRefusal(room: RoomConv): string | undefined {
	return room.membership.state === "joined" ? room.membership.refused?.code : joinStop(room);
}
export type DirectoryConv = Extract<Conv, { type: "directory" }>;
/** A room or a direct line: the conversations a workspace can name. */
export type SessionConv = RoomConv | DmConv;

export function isSessionConv(conv: Conv): conv is SessionConv {
	return conv.type !== "directory";
}

export interface Invitation {
	id: string;
	/** The directory the invitation came through. */
	dir: DirId;
	label: string;
	from: string;
}

/** The bridge half of a room's standing facts. */
export type BridgeFacts = NonNullable<RoomFacts["bridge"]>;

/** Whether this conversation keeps or relays one part of a message that no
 * capability stands for: the link previews a line names, or the typing
 * signal. A room answers from what it stated at arrival. A room that stated
 * nothing has not said it lacks anything, so it answers yes and keeps every
 * control. A direct line carries both. A directory carries no messages. */
export function conversationCarries(conv: Conv | null, feature: RoomFeature): boolean {
	if (conv === null || conv.type === "directory") return false;
	if (feature === "profiles") return conv.type === "room" && conv.carries?.profiles === true;
	if (conv.type === "dm") return true;
	return conv.carries === undefined || conv.carries[feature];
}

/** A direct line that takes nothing until its reader reconnects it, or null
 * for one that needs no press. */
export function endedLine({ line }: DmConv): Extract<DmLine, { state: "uncertain" | "closed" }> | null {
	return line.state === "uncertain" || line.state === "closed" ? line : null;
}

/** Whether this conversation takes files: a direct line always does, and a
 * room does when this membership holds the files facet the room handed over
 * at subscribe. The facet leaves with the seat, so a room this session is not
 * in has not said no, unless its bridge is known to carry text only. The
 * attach control, the drop target, and a pasted file are drawn from this. */
export function conversationTakesFiles(conv: Conv | null): boolean {
	if (conv === null || conv.type === "directory") return false;
	if (conv.type === "dm") return true;
	return conv.grants.has("files") || (conv.membership.state !== "joined" && conv.bridge == null);
}

/** Whether a log holds a line not sent, the only copy of what it says. */
export function holdsUnsentLine(lines: readonly Item[]): boolean {
	return lines.some((line) => line.kind === "chat" && line.unsent != null);
}

/** The whole `say` a room message was sent with and the name its first send
 * gave the room. A line keeps them for as long as it can be sent again. */
export interface SendAgain {
	readonly name: string;
	readonly args: readonly string[];
}

/** A posted SVG as it is drawn: an image of its own, and its size. */
export interface SvgPicture {
	readonly url: string;
	readonly width: number;
	readonly height: number;
}

/** A line as it was submitted, ready to send. */
export interface SubmittedLine {
	readonly kind: "send";
	readonly original: string;
	readonly text: string;
	readonly files: readonly File[];
	readonly previewUrls: readonly string[];
}
