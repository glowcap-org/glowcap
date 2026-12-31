// What a room says of itself, and who is in it and typing, as the session last
// reported it.
import { getConv, put } from "../chat/convs.ts";
import type { BridgeFacts } from "../chat/conversation.ts";
import { NO_MEMBERS, NO_TYPERS, type RoomsStore } from "../store.ts";
import type { RoomCarries } from "../../../../lib/room/message.ts";
import type { RoomMemberState } from "../../../../lib/room/presence.ts";
import { isSubjectEmpty, type Subject } from "../../../../lib/room/subject.ts";

/** What a room says it is about. The empty subject takes it down, so the room
 * holds no subject afterward. */
export function setSubject(store: RoomsStore, key: string, subject: Subject): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room") return;
	const next = isSubjectEmpty(subject) ? undefined : subject;
	if (subjectsEqual(conv.subject, next)) return;
	const { subject: _subject, ...base } = conv;
	put(store, next === undefined ? base : { ...base, subject: next });
}

function subjectsEqual(a: Subject | undefined, b: Subject | undefined): boolean {
	return a?.description === b?.description && a?.link === b?.link;
}

/** What a room will carry in one line, in bytes. See `lineBytes`. */
export function setLineBytes(store: RoomsStore, key: string, lineBytes: number): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room" || conv.lineBytes === lineBytes) return;
	put(store, { ...conv, lineBytes });
}

/** How many members watch a room off its roster. See `readWatching`. */
export function setWatching(store: RoomsStore, key: string, watching: number): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room" || conv.watching === watching) return;
	put(store, { ...conv, watching });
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
export function setBridgeFacts(store: RoomsStore, key: string, bridge: BridgeFacts): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room") return;
	if (BRIDGE_FIELDS.every((field) => conv.bridge?.[field] === bridge[field])) return;
	put(store, { ...conv, bridge });
}

const CARRIES_FIELD_SET: Record<keyof RoomCarries, true> = {
	profiles: true,
	previews: true,
	typing: true,
};
const CARRIES_FIELDS = Object.keys(CARRIES_FIELD_SET) as readonly (keyof RoomCarries)[];

/** What a room keeps or relays of a message, as a line stated it. See
 * `readCarries`. */
export function setCarries(store: RoomsStore, key: string, carries: RoomCarries): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room") return;
	if (conv.carries && CARRIES_FIELDS.every((field) => conv.carries?.[field] === carries[field])) return;
	put(store, { ...conv, carries });
}

export function membersOf(
	store: RoomsStore,
	key: string | null,
): ReadonlyMap<string, RoomMemberState> {
	return key == null ? NO_MEMBERS : store.get().members.get(key) ?? NO_MEMBERS;
}

export function typersOf(
	store: RoomsStore,
	key: string | null,
): ReadonlySet<string> {
	return key == null ? NO_TYPERS : store.get().typers.get(key) ?? NO_TYPERS;
}

export function setTyper(store: RoomsStore, key: string, who: string, typing: boolean): void {
	if (getConv(store, key) == null) return;
	const current = typersOf(store, key);
	if (current.has(who) === typing) return;
	const names = new Set(current);
	if (typing) names.add(who);
	else names.delete(who);
	const typers = new Map(store.get().typers);
	if (names.size === 0) typers.delete(key);
	else typers.set(key, names);
	store.set({ typers });
}
