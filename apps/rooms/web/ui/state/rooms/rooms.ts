// What this tab remembers about one room it is in.
//
// The module next door owns which conversations exist and how to find one.
// This owns what is true of a room once found: what its reader told the bridge
// behind it, what the room's policy and membership are, and which of its
// authorities this tab holds. Each is a small replace-if-changed write, because
// the store rewrites a conversation object only when something actually
// moved and a needless rewrite re-renders a roster.

import { joinRefusal, type RoomConv, type RoomMembership } from "../chat/conversation.ts";
import type { RoomsStore, State } from "../store.ts";
import { getConv, put } from "../chat/convs.ts";
import { type DirView, saidSession } from "./directory.ts";
import { refusedName } from "./refused_name.ts";
import { retireRoomLineIds } from "../chat/items.ts";
import type { RoomRoster } from "../../../../lib/room/presence.ts";
import type { RoomPolicy } from "../../../../lib/room/policy.ts";
import {
	INVITATION_ENDED,
	NO_SUCH_ROOM,
	NOT_ROOM_MEMBER,
	ROOM_RETIRED,
} from "../../../../lib/generated/failure_codes.ts";

/** Where the reader stands in a room. Every surface that says or offers
 * something about it reads this one answer. In the room:
 * - `posts`: able to post.
 * - `reads`: with a read-only seat.
 * - `watching`: off its roster, because they asked only to watch or have no
 *   name in its directory, until they join.
 * - `unlinked`: in a bridged room without being on the network behind it, so
 *   they read it, and the bridge takes no line from them.
 *
 * On the way in, with nothing to press:
 * - `joining`: Rooms is going in now.
 * - `away`: the room waits for its directory, which is not connected.
 *
 * Out of it, until the reader acts:
 * - `join`: nothing failed, or the room put them out. They choose a name, or go in.
 * - `retry`: the last join failed, and the same one can be tried again.
 * - `access`: they need a new link or invitation. */
export type RoomPlace = "posts" | "reads" | "watching" | "unlinked" | RoomWay;
/** A place outside the room, which is also the way back in. */
export type RoomWay = "joining" | "away" | "join" | "retry" | "access";

export function roomPlace(state: Pick<State, "dirs" | "members">, room: RoomConv): RoomPlace {
	const dir = state.dirs.get(room.dir);
	switch (room.membership.state) {
		case "joining":
			return saidSession(dir) === "disconnected" ? "away" : "joining";
		case "joined":
			if (room.membership.seat?.watching) return "watching";
			if (room.membershipKind === "observer") return "reads";
			return state.members.get(room.key)?.get(dir?.nick ?? "")?.seat?.state === "rooms" ? "unlinked" : "posts";
		case "unavailable": {
			const { stopped } = room.membership;
			// Someone the room put out can ask to go back in, as if they had left.
			const out = stopped == null || stopped === NOT_ROOM_MEMBER;
			const gone = stopped === NO_SUCH_ROOM || stopped === ROOM_RETIRED;
			const linkless = room.held && room.linkToken == null;
			if (roomEntranceEnded(room) || (linkless && (out || gone))) return "access";
			return out || refusedName(stopped) != null ? "join" : "retry";
		}
	}
}
/** `place` when it is outside the room, or null inside it. */
export function roomWay(place: RoomPlace): RoomWay | null {
	return place === "posts" || place === "reads" || place === "watching" || place === "unlinked" ? null : place;
}

/** Whether `conv` has no way in left: its link was revoked, or its join was
 * refused because its invitation was spent, which the membership report marks
 * (`supervisionReport`). Only a new link or invitation, or its directory's
 * listing, can bring it back. */
export function roomEntranceEnded(conv: RoomConv): boolean {
	return !conv.entrance || joinRefusal(conv) === INVITATION_ENDED;
}
/** Whether a room with no way in left can be entered by name instead: its
 * directory lists a room of that name that anyone may join. Only the listing
 * this page holds is read, so an unread directory answers no. */
export function endedEntranceListed(conv: RoomConv, dir: Pick<DirView, "liveRooms"> | undefined): boolean {
	if (!roomEntranceEnded(conv) || dir == null) return false;
	const named = [...dir.liveRooms.values()].filter((live) => live.name === conv.id);
	return named.length === 1 && named[0].offers != null;
}
export function setRoomPolicy(store: RoomsStore, key: string, policy: RoomPolicy): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room") return;
	put(store, { ...conv, policy, policyHeard: true });
}

/** Whether a private-room address should still wait for the room named
 * `name` to state its policy before reading it as open.
 *
 * A room restored from the workspace reads as open until its directory says
 * otherwise. The wait ends when the room is unavailable, because it will not
 * answer. A directory that lost its connection is dialed again, so its room
 * still answers once it is back, and until then the page shows what it shows
 * with no room open. */
export function roomPolicyPending(state: Pick<State, "convs">, name: string): boolean {
	for (const conv of state.convs.values()) {
		if (conv.type !== "room" || conv.id !== name || conv.policyHeard) continue;
		if (conv.membership.state === "unavailable") continue;
		return true;
	}
	return false;
}

/** Say, or with null take back, why the watcher of room `key` was not let join. */
export function setWatcherRefused(
	store: RoomsStore,
	key: string,
	refused: { readonly issue: string; readonly code: string } | null,
): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room" || conv.membership.state !== "joined") return;
	setRoomMembership(store, key, { ...conv.membership, refused: refused ?? undefined });
}

/** Move room `key` to `next`, dropping what only its last membership held. A
 * room already there keeps the object, and so the seat, it has. */
export function setRoomMembership(store: RoomsStore, key: string, next: RoomMembership): void {
	const conv = getConv(store, key);
	if (conv?.type !== "room") return;
	const last = conv.membership;
	if (
		last.state === next.state &&
		(last.state !== "joining" || next.state !== "joining" || last.watching === next.watching) &&
		(last.state !== "unavailable" || next.state !== "unavailable" ||
			(last.issue === next.issue && last.stopped === next.stopped)) &&
		(last.state !== "joined" || next.state !== "joined" ||
			(last.refused?.issue === next.refused?.issue && last.refused?.code === next.refused?.code))
	) return;
	if (next.state !== "joined") retireRoomLineIds(store, key);
	// Going back in shows who was here until the next seat says who is, or its
	// directory's drop has lasted (`forgetRosters`). Anyone put out sees nobody.
	if (next.state === "unavailable") forgetRosters(store, [key]);
	put(store, { ...conv, membership: next });
}

/** Let go of who was in the rooms at `keys`. */
export function forgetRosters(store: RoomsStore, keys: Iterable<string>): void {
	const { members } = store.get();
	let rosters: Map<string, RoomRoster> | undefined;
	for (const key of keys) {
		if (!members.has(key)) continue;
		rosters ??= new Map(members);
		rosters.delete(key);
	}
	if (rosters) store.set({ members: rosters });
}
