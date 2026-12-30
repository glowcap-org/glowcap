// The page projects room activity here. Managed session intent owns grants,
// standing and ignored names.
import type { BridgeFacts, RoomConv } from "./conversation.ts";
import type { DirId } from "./directory.ts";
import type { RoomCarries } from "../../lib/room/message.ts";
import { NO_MEMBERS, NO_TYPERS, type PageProjection } from "./store/projection.ts";
import type { RoomMemberState } from "../../lib/room/presence.ts";
import { isSubjectEmpty, type Subject } from "../../lib/room/subject.ts";
import { getConv, put } from "./store/convs.ts";
export * from "./store/projection.ts";
export * from "./store/chrome.ts";
export * from "./store/layers.ts";
export * from "./store/drafts.ts";
export * from "./store/unsent.ts";
export * from "./store/archive.ts";
export * from "./store/convs.ts";
export * from "./store/rooms.ts";
export * from "./store/items.ts";
export * from "./store/sent_lines.ts";
export * from "./store/ended_changes.ts";
export * from "./store/dirs.ts";
export * from "./store/reaching.ts";
export * from "./store/trouble.ts";

// ── Room membership and typing ────────────────────────────────────────────

/** What a room says it is about. The empty subject takes it down, so the room
 * holds no subject afterward. */
export function setSubject(projection: PageProjection, key: string, subject: Subject): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	const next = isSubjectEmpty(subject) ? undefined : subject;
	if (subjectsEqual(conv.subject, next)) return;
	const { subject: _subject, ...base } = conv;
	put(projection, next === undefined ? base : { ...base, subject: next });
}

function subjectsEqual(a: Subject | undefined, b: Subject | undefined): boolean {
	return a?.description === b?.description && a?.link === b?.link;
}

/** What a room will carry in one line, in bytes. See `lineBytes`. */
export function setLineBytes(projection: PageProjection, key: string, lineBytes: number): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room" || conv.lineBytes === lineBytes) return;
	put(projection, { ...conv, lineBytes });
}

/** How many members watch a room off its roster. See `readWatching`. */
export function setWatching(projection: PageProjection, key: string, watching: number): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room" || conv.watching === watching) return;
	put(projection, { ...conv, watching });
}

// Keep the comparison exhaustive as bridge facts evolve.
const BRIDGE_FIELD_SET: Record<keyof BridgeFacts, true> = {
	prefix: true,
	badge: true,
	said: true,
	scope: true,
};
const BRIDGE_FIELDS = Object.keys(BRIDGE_FIELD_SET) as readonly (keyof BridgeFacts)[];

/** What the bridge behind a room calls its own, as a line stated it. See
 * `readBridge`. */
export function setBridgeFacts(projection: PageProjection, key: string, bridge: BridgeFacts): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	if (BRIDGE_FIELDS.every((field) => conv.bridge?.[field] === bridge[field])) return;
	put(projection, { ...conv, bridge });
}

const CARRIES_FIELD_SET: Record<keyof RoomCarries, true> = {
	profiles: true,
	previews: true,
	typing: true,
};
const CARRIES_FIELDS = Object.keys(CARRIES_FIELD_SET) as readonly (keyof RoomCarries)[];

/** What a room keeps or relays of a message, as a line stated it. See
 * `readCarries`. */
export function setCarries(projection: PageProjection, key: string, carries: RoomCarries): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	if (conv.carries && CARRIES_FIELDS.every((field) => conv.carries?.[field] === carries[field])) return;
	put(projection, { ...conv, carries });
}

/** Remember what this conversation just submitted, including a command that
 * never became a chat line. Empty text is not a submission worth recalling, and a
 * conversation that has already left is not one: last sent dies with it. */
export function rememberLastSent(projection: PageProjection, key: string, text: string): void {
	if (text === "" || !projection.get().convs.has(key)) return;
	const lastSent = new Map(projection.get().lastSent);
	lastSent.set(key, text);
	projection.set({ lastSent });
}

export function lastSentFor(projection: PageProjection, key: string | null): string | undefined {
	return key === null ? undefined : projection.get().lastSent.get(key);
}
// ── Where this reader stands, at three levels ──────────────────────────────
//
// One word (empty for here, otherwise why they stepped out) and three places
// it can be said, each falling through to the next:
//
//   the room       what they said in this room alone
//   the directory  what they said on this server, the way IRC means away
//   the reader     what they said everywhere, the answer with no qualifier
//
// A level holds null while it has nothing of its own to say, so setting the
// outermost one moves every room that has not been given a word of its own, and
// a room that has been keeps it. What each level is *for* is in its field's doc.
// This is where the three meet.
//
// The intention, not the standing: what a roster shows is the room's word about
// a member, and this is what makes that word survive a membership. A reconnect
// enters a room as somebody new, and nobody would say it again.

/** Where this reader stands in one room: the room's own word, or the
 * directory's, or theirs. */

export function standingFor(projection: PageProjection, key: string): string {
	const s = projection.get();
	const conv = getConv(projection, key, s);
	if (conv?.type !== "room") return s.standing;
	return conv.standing ?? s.dirs.get(conv.dir)?.standing ?? s.standing;
}

/** Where this reader stands on one directory, for a room it has not spoken for
 * itself: the directory's own word, or theirs. */
export function standingOn(projection: PageProjection, dir: DirId): string {
	const s = projection.get();
	return s.dirs.get(dir)?.standing ?? s.standing;
}

/** Record what the conversation's current history request learned. */
export function setEarlierHistory(
	projection: PageProjection,
	key: string,
	earlierHistory: RoomConv["earlierHistory"],
): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room" || conv.earlierHistory === earlierHistory) return;
	put(projection, { ...conv, earlierHistory });
}

export function membersOf(
	projection: PageProjection,
	key: string | null,
): ReadonlyMap<string, RoomMemberState> {
	return key == null ? NO_MEMBERS : projection.get().members.get(key) ?? NO_MEMBERS;
}

export function typersOf(
	projection: PageProjection,
	key: string | null,
): ReadonlySet<string> {
	return key == null ? NO_TYPERS : projection.get().typers.get(key) ?? NO_TYPERS;
}

export function setTyper(projection: PageProjection, key: string, who: string, typing: boolean): void {
	if (getConv(projection, key) == null) return;
	const current = typersOf(projection, key);
	if (current.has(who) === typing) return;
	const names = new Set(current);
	if (typing) names.add(who);
	else names.delete(who);
	const typers = new Map(projection.get().typers);
	if (names.size === 0) typers.delete(key);
	else typers.set(key, names);
	projection.set({ typers });
}
