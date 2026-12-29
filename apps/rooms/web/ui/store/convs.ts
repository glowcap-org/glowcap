// Conversations this tab holds: rooms, direct lines, and the keys that name them.
//
// A room's identity is its directory and its name. A direct line's is the
// introduction that opened it. The page reaches these through `store.ts`.

import type { Conv, ConvBase, DirectoryConv, DmConv, RoomConv, SessionConv } from "../conversation.ts";
import type { DirId, DirView } from "../directory.ts";
import { openRoomPolicy, roomIsListed, type RoomPolicy, roomPreset } from "../room_policy.ts";
import type { PageProjection, State } from "./projection.ts";
import { isSelf } from "./dirs.ts";

// ── Conversations ─────────────────────────────────────────────────────────
/** A room's key is its directory and its name together, because a room name only
 * means anything inside the directory that granted it. Two clients naming one
 * room on one directory mean one room. The same name on another directory is
 * somewhere else entirely.
 *
 * A direct line's key is minted per introduction and never derived from a name,
 * which is why only rooms have a key function. It carries its directory in a
 * field instead, for the same reason: the nickname it reaches is that
 * directory's to grant.
 *
 * The two halves are joined by a NUL, and it is written as an escape and never
 * as a raw byte. A locator may hold any character a URI may and a room name may
 * hold a space, so a separator drawn from that alphabet lets one pair spell
 * another pair's key. The typing timers join their two halves the same way and
 * for the same reason. A raw NUL in the source would make the file binary, and
 * every text tool then skips it without saying so. */
function roomKey(dir: DirId, name: string): string {
	return "room:" + dir + "\u0000" + name.toLowerCase();
}

/** One view per held directory. Recreated when shown. Never a workspace row. */
function directoryKey(dir: DirId): string {
	return "directory:" + dir;
}

/** A draft's key, which only `draftKey` mints. A conversation's key alone
 * names its main draft and not a thread's, so the preview verbs take this. */
export type DraftKey = string & { readonly __draft: unique symbol };

/** The key of the draft a composer writes: the conversation's own, or a
 * room thread's, which posts into that thread. The session keeps both. */
export function draftKey(convKey: string, thread?: string): DraftKey {
	return (thread == null ? convKey : `${convKey}\nin:${thread}`) as DraftKey;
}

/** The conversation a draft key writes into. */
export function draftConv(key: string): string {
	return key.split("\n", 1)[0] ?? key;
}

/** The thread a draft key writes into, or undefined for the conversation's
 * own draft. */
export function draftThread(key: string): string | undefined {
	const at = key.indexOf("\nin:");
	return at < 0 ? undefined : key.slice(at + 4);
}

/** The conversation a leave or close should stand on next: a room or a
 * direct line, never a directory view. Those views are this tab's, not a
 * place a room was sitting in front of. */
export function nextStandingKey(convs: ReadonlyMap<string, Conv>): string | undefined {
	for (const conv of convs.values()) {
		if (conv.type !== "directory") return conv.key;
	}
	return undefined;
}

// Introductions this tab has opened are counted on the page projection. A
// direct conversation is keyed on the introduction rather than on the member's
// nick. The nick is a claim the room grants and reclaims, so keying a
// conversation on it would let a thread (same title, same history) change hands:
// when the claim moved, the next message would be redeemed to whoever held the
// name.

export function getConv(
	projection: PageProjection,
	key: string | null,
	s: Readonly<Pick<State, "convs">> = projection.get(),
): Conv | null {
	return key === null ? null : s.convs.get(key) ?? null;
}

/** The listed room this tab already holds for `dir` and `name`.
 *
 * A name-key and a publication-key are two spellings of the same listed room.
 * Preferring the publication identity keeps a bridge from becoming a second join. Private rooms
 * are not found by label: two of them may share one, and only the key tells
 * them apart. */
export function existingRoom(
	projection: PageProjection,
	dir: DirId,
	name: string,
): RoomConv | null {
	const want = name.toLowerCase();
	let found: RoomConv | null = null;
	for (const conv of projection.get().convs.values()) {
		if (conv.type !== "room" || conv.dir !== dir || conv.held || conv.id.toLowerCase() !== want) continue;
		if (found == null || conv.publicationId != null) found = conv;
	}
	return found;
}

/** The conversation whose durable id is `persistId`, or null. Session commands
 * and snapshots name conversations this way. This tab's map is keyed on `key`. */
export function convByPersistId(
	projection: PageProjection,
	persistId: string,
	s: Readonly<Pick<State, "convs">> = projection.get(),
): SessionConv | null {
	for (const conversation of s.convs.values()) {
		if (conversation.type !== "directory" && conversation.persistId === persistId) return conversation;
	}
	return null;
}

export function activeConv(projection: PageProjection): Conv | null {
	return getConv(projection, projection.get().activeKey);
}

/** The directory a reader means by "here": the one the open conversation is on,
 * or the first this tab holds while the join card is up. */
export function directoryHere(conv: Conv | null, dirs: ReadonlyMap<DirId, DirView>): DirView | null {
	if (conv != null) {
		const directory = dirs.get(conv.dir);
		if (directory != null) return directory;
	}
	for (const directory of dirs.values()) return directory;
	return null;
}

export function actingDir(
	projection: PageProjection,
	s: Readonly<Pick<State, "activeKey" | "convs" | "dirs">> = projection.get(),
): DirView | null {
	return directoryHere(s.activeKey === null ? null : s.convs.get(s.activeKey) ?? null, s.dirs);
}

/** Replace the fields both kinds of conversation share, keeping the kind's own.
 *
 * The generic is what keeps a room's patch off a direct line, which is the whole
 * reason `Conv` is a union: spreading it directly loses the discriminant, and a
 * cast at each call site would give that enforcement away. */
export function patch<C extends Conv>(conv: C, fields: Partial<ConvBase>): C {
	return Object.assign({}, conv, fields);
}

/** Put a conversation into the map, replacing whatever was there.
 *
 * Whether a room is held is what its policy says, so it is settled here rather
 * than by whoever wrote the room. The two were set together when the room was
 * first seen and only the policy moved afterwards, which left every surface
 * reading `held` (the rail's mark, the topbar, the card, the log, the
 * composer's addressee) drawing the standing the room arrived with. Two
 * writers already move the policy and only one of them would have remembered.
 * Every writer comes through here. */
export function put(projection: PageProjection, conv: Conv): void {
	// Leaving a closing retires its press, even when another device restored the line.
	if (
		conv.type === "dm" && conv.line !== "closed" && conv.openingUncertain !== true && conv.reconnectAttempt != null
	) {
		conv = { ...conv, reconnectAttempt: undefined };
	}
	const settled = conv.type === "room" && conv.held !== (roomPreset(conv.policy) === "private")
		? { ...conv, held: !conv.held }
		: conv;
	const convs = new Map(projection.get().convs);
	convs.set(settled.key, settled);
	projection.set({ convs });
}

interface RoomIdentity {
	key?: string;
	persistId?: string;
	publicationId?: string;
	reconnect?: "manual" | "requested";
	policy?: RoomPolicy;
}

/** The conversation for a room, made if this tab has none under its key. The
 * session gives each row's key, because a private room's name is not unique. */
export function ensureRoom(projection: PageProjection, dir: DirId, name: string, identity?: RoomIdentity): RoomConv {
	const existing = getConv(projection, identity?.key ?? roomKey(dir, name));
	if (existing?.type === "room") return existing;
	const conv: RoomConv = {
		id: name,
		key: identity?.key ?? roomKey(dir, name),
		dir,
		persistId: identity?.persistId ?? crypto.randomUUID(),
		type: "room",
		membership: "joining",
		membershipIssue: "",
		earlierHistory: "unasked",
		grants: new Set(),
		membershipKind: "participant",
		policy: identity?.policy ?? openRoomPolicy(),
		standing: null,
		standingPending: false,
		held: false,
		policyHeard: false,
		...(identity?.reconnect == null ? {} : { reconnect: identity.reconnect }),
		...(identity?.publicationId == null ? {} : { publicationId: identity.publicationId }),
	};
	put(projection, conv);
	return conv;
}

/** The conversation for a held directory, made if this tab has none.
 *
 * It is this tab's view of the directory, not a room and not a checkpoint row.
 * Showing it again reuses the same key. Leaving the directory forgets it. */
export function ensureDirectory(projection: PageProjection, dir: DirId): DirectoryConv {
	const key = directoryKey(dir);
	const existing = getConv(projection, key);
	if (existing?.type === "directory") return existing;
	const conv: DirectoryConv = { type: "directory", id: dir, key, dir };
	put(projection, conv);
	return conv;
}

/** The listed rooms this tab holds on `dir`: the rooms `/link <room>` names
 * and completes. A private room's id is a label, not a name anyone can find
 * the room by, so it is not among them. */
export function listedRoomsOn(convs: ReadonlyMap<string, Conv>, dir: DirId): RoomConv[] {
	const rooms: RoomConv[] = [];
	for (const conv of convs.values()) {
		if (conv.type === "room" && conv.dir === dir && roomIsListed(conv.policy)) rooms.push(conv);
	}
	return rooms;
}

/** The directories this tab holds with nothing open on them.
 *
 * Holding one is a live session and a name registered on it, so a directory with
 * no rooms and no direct lines is not nothing: it is a connection the reader is
 * paying for and a name somebody else cannot take, with no row anywhere saying
 * so. Leaving the last room on a server reaches that state. Listing it here
 * also spares every other row a directory caption to tell it apart from rooms
 * on a directory that is not on screen.
 *
 * The home directory is listed like any other: a home that stops answering
 * with no rooms open would otherwise have no row saying so. */
export function emptyDirs(
	s: Readonly<Pick<State, "convs" | "dirs">>,
): DirView[] {
	const busy = new Set<DirId>();
	for (const conv of s.convs.values()) {
		if (conv.type === "directory") continue;
		busy.add(conv.dir);
	}
	return [...s.dirs.values()].filter((dir) => !busy.has(dir.id));
}

/** Rebuild one direct-conversation record without claiming its old live
 * introduction survived. A fresh send requires the same registration ID.
 * A later holder of the displayed nickname receives a new conversation. */
export function restoreDm(
	projection: PageProjection,
	dir: DirId,
	peer: string,
	peerRegistrationId: string,
	persistId: string,
	closed: boolean,
): DmConv | null {
	if (isSelf(projection, dir, peer)) return null;
	const conv: DmConv = {
		id: peer,
		key: "dm:" + projection.nextIntroduction(),
		dir,
		persistId,
		type: "dm",
		peerRegistrationId,
		line: closed ? "closed" : "introducing",
	};
	put(projection, conv);
	return conv;
}

/** Drop a conversation. If it was the one on screen, nothing is on screen now:
 * the caller chooses where to go next, but it cannot leave `activeKey` naming a
 * conversation that is gone.
 *
 * Its lines go the way every other line goes, through the release seam, and
 * they go before the row does: the seam finds the session by asking this store
 * which directory the conversation was on, so a conversation deleted first is
 * one whose lines cannot be given back. A caller that handed its
 * history over itself before calling this would work until one caller forgot,
 * which is the same shape as any
 * invariant kept by everybody remembering rather than by the seam that owns
 * it. */
export function forgetConv(projection: PageProjection, key: string): void {
	const state = projection.get();
	projection.letLinesGo(key, state.histories.get(key) ?? []);
	const convs = new Map(state.convs);
	convs.delete(key);
	// The draft goes with it. What was half-written to a room is addressed to
	// that room, so it cannot outlive it, and its attachments are open file
	// handles this tab would otherwise hold for a conversation that is gone.
	const drafts = new Map(state.drafts);
	for (const held of drafts.keys()) if (draftConv(held) === key) drafts.delete(held);
	const lastSent = new Map(state.lastSent);
	lastSent.delete(key);
	const typers = new Map(state.typers);
	typers.delete(key);
	const members = new Map(state.members);
	members.delete(key);
	const histories = new Map(state.histories);
	histories.delete(key);
	const unreads = new Map(state.unreads);
	unreads.delete(key);
	const gone = { convs, drafts, lastSent, typers, members, histories, unreads };
	if (state.activeKey === key) {
		projection.set({ ...gone, activeKey: null, aboutConv: false, aboutConvLeave: false });
	} else projection.set(gone);
}
