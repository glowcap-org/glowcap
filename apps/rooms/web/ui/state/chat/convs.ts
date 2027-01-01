// Conversations this tab holds: rooms, direct lines, and the keys that name them.
//
// A room's identity is its directory and its name. A direct line's is the
// introduction that opened it. The page reaches these through `all.ts`.

import type { DirId } from "../../rust/directory_id.ts";
import type { Conv, DirectoryConv, DmConv, RoomConv, SessionConv } from "./conversation.ts";
import { type DirView, liveRoomKey } from "../rooms/directory.ts";
import { openRoomPolicy } from "../rooms/room_policy.ts";
import { roomIsListed, type RoomPolicy, roomPreset } from "../../../../lib/room/policy.ts";
import type { RoomsStore, State } from "../store.ts";
import { dirNick, isSelf } from "../rooms/dirs.ts";
import { layersAfter } from "../view/layers.ts";

// ── Conversations ─────────────────────────────────────────────────────────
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

// Introductions this tab has opened are counted on the store. A
// direct conversation is keyed on the introduction rather than on the member's
// nick. The nick is a claim the room grants and reclaims, so keying a
// conversation on it would let a thread (same title, same history) change hands:
// when the claim moved, the next message would be redeemed to whoever held the
// name.

export function getConv(
	store: RoomsStore,
	key: string | null,
	s: Readonly<Pick<State, "convs">> = store.get(),
): Conv | null {
	return key === null ? null : s.convs.get(key) ?? null;
}

/** The room this tab already holds under `name` in `dir`, or null.
 *
 * A listed room is found whatever the name's case. Its publication id cannot
 * say whether the directory's live row is the same room: a room looked up by
 * name and the same room listed live have different ones. A private room goes
 * by its exact label, and only when no other private room here shares it. A
 * public room this tab does not hold never takes the name from it. */
export function existingRoom(
	{ convs }: Pick<State, "convs">,
	dir: DirId,
	name: string,
): RoomConv | null {
	let listed: RoomConv | null = null;
	const labeled: RoomConv[] = [];
	for (const conv of convs.values()) {
		if (conv.type !== "room" || conv.dir !== dir) continue;
		if (conv.held) {
			if (conv.id === name) labeled.push(conv);
		} else if (liveRoomKey(conv.id) === liveRoomKey(name)) {
			if (listed == null || conv.publicationId != null) listed = conv;
		}
	}
	return listed ?? (labeled.length === 1 ? labeled[0] : null);
}

/** The conversation whose durable id is `persistId`, or null. Session commands
 * and snapshots name conversations this way. This tab's map is keyed on `key`. */
export function convByPersistId(
	store: RoomsStore,
	persistId: string,
): SessionConv | null {
	for (const conversation of store.get().convs.values()) {
		if (conversation.type !== "directory" && conversation.persistId === persistId) return conversation;
	}
	return null;
}

export function activeConv(store: RoomsStore): Conv | null {
	return getConv(store, store.get().activeKey);
}

/** The directory a reader means by "here": the one the open conversation is on,
 * or their home directory when none is open. A tab without a home directory
 * takes the first it holds. */
export function actingDir(s: Readonly<Pick<State, "activeKey" | "convs" | "dirs" | "homeDirectory">>): DirView | null {
	const conv = s.activeKey === null ? null : s.convs.get(s.activeKey);
	const open = conv == null ? null : s.dirs.get(conv.dir);
	const home = s.homeDirectory == null ? null : s.dirs.get(s.homeDirectory);
	return open ?? home ?? s.dirs.values().next().value ?? null;
}

/** Put a conversation into the map, replacing whatever was there.
 *
 * Whether a room is held is what its policy says, so it is settled here rather
 * than by whoever wrote the room. Every writer comes through here. */
export function put(store: RoomsStore, conv: Conv): void {
	const settled = conv.type === "room" && conv.held !== (roomPreset(conv.policy) === "private")
		? { ...conv, held: !conv.held }
		: conv;
	const convs = new Map(store.get().convs);
	convs.set(settled.key, settled);
	store.set({ convs });
}

interface RoomIdentity {
	/** The session row this room is drawn from. */
	persistId: string;
	publicationId?: string;
	policy?: RoomPolicy;
}

/** The conversation for a room, made if this tab has none for its session row.
 * The row names it, because a private room's name is not unique. */
export function ensureRoom(store: RoomsStore, dir: DirId, name: string, identity: RoomIdentity): RoomConv {
	const key = "room:" + identity.persistId;
	const existing = getConv(store, key);
	if (existing?.type === "room") return existing;
	const conv: RoomConv = {
		id: name,
		key,
		dir,
		persistId: identity.persistId,
		type: "room",
		membership: { state: "joining" },
		earlierHistory: "unasked",
		grants: new Set(),
		membershipKind: "participant",
		policy: identity.policy ?? openRoomPolicy(),
		standing: null,
		standingPending: false,
		entrance: true,
		held: false,
		policyHeard: false,
		...(identity.publicationId == null ? {} : { publicationId: identity.publicationId }),
	};
	put(store, conv);
	return conv;
}

/** The conversation for a held directory, made if this tab has none.
 *
 * It is this tab's view of the directory, not a room and not a workspace row.
 * Showing it again reuses the same key. Leaving the directory forgets it. */
export function ensureDirectory(store: RoomsStore, dir: DirId): DirectoryConv {
	const key = directoryKey(dir);
	const existing = getConv(store, key);
	if (existing?.type === "directory") return existing;
	const conv: DirectoryConv = { type: "directory", id: dir, key, dir };
	put(store, conv);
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

/** The reader's own name in `conv`: the one a direct conversation was opened
 * under, and the one the directory grants anywhere else. */
export function ownNick(store: RoomsStore, conv: Conv): string {
	return (conv.type === "dm" ? conv.nick : "") || dirNick(store, conv.dir);
}

/** Rebuild one direct-conversation record without claiming its old live
 * introduction survived. A fresh send requires the same registration ID.
 * A later holder of the displayed nickname receives a new conversation. */
export function restoreDm(
	store: RoomsStore,
	dir: DirId,
	peer: string,
	peerRegistrationId: string,
	persistId: string,
	closed: boolean,
	nick = "",
): DmConv | null {
	if (isSelf(store, dir, peer)) return null;
	const conv: DmConv = {
		id: peer,
		key: "dm:" + store.nextIntroduction(),
		dir,
		persistId,
		type: "dm",
		peerRegistrationId,
		nick,
		line: { state: closed ? "closed" : "introducing" },
	};
	put(store, conv);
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
export function forgetConv(store: RoomsStore, key: string): void {
	const state = store.get();
	store.letLinesGo(key, state.histories.get(key) ?? []);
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
	store.set(state.activeKey === key ? { ...gone, ...offScreen(state) } : gone);
}

/** No conversation on screen, and no card left up about the one that was. */
export function offScreen(state: Readonly<State>): Pick<State, "activeKey" | "layers"> {
	return { activeKey: null, layers: layersAfter(state.layers, { act: "close", kind: "conversation" }) };
}

/** Remember what this conversation just submitted, including a command that
 * never became a chat line. Empty text is not a submission worth recalling, and a
 * conversation that has already left is not one: last sent dies with it. */
export function rememberLastSent(store: RoomsStore, key: string, text: string): void {
	if (text === "" || !store.get().convs.has(key)) return;
	const lastSent = new Map(store.get().lastSent);
	lastSent.set(key, text);
	store.set({ lastSent });
}

export function lastSentFor(store: RoomsStore, key: string | null): string | undefined {
	return key === null ? undefined : store.get().lastSent.get(key);
}

/** Record what the conversation's current history request learned. */
export function setEarlierHistory(
	store: RoomsStore,
	key: string,
	earlierHistory: RoomConv["earlierHistory"],
): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room" || conv.earlierHistory === earlierHistory) return;
	put(store, { ...conv, earlierHistory });
}
