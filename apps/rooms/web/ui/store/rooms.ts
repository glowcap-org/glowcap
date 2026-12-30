// What this tab remembers about one room it is in.
//
// The module next door owns which conversations exist and how to find one.
// This owns what is true of a room once found: what its reader told the bridge
// behind it, what the room's policy and membership are, and which of its
// authorities this tab holds. Each is a small replace-if-changed write, because
// the projection rewrites a conversation object only when something actually
// moved and a needless rewrite re-renders a roster.

import { joinStop, type RoomConv, type RoomMembership } from "../conversation.ts";
import type { PageProjection, State } from "./projection.ts";
import { getConv, put } from "./convs.ts";
import type { DirId, DirView, SessionPhase } from "../directory.ts";
import { retireRoomLineIds } from "./items.ts";
import type { RoomPolicy } from "../room_policy.ts";
import { INVITATION_ENDED, NO_SUCH_ROOM, ROOM_RETIRED } from "../../../lib/failure_data.ts";

/** Where the reader stands in a room, which decides what they can do there:
 * - `out`: not in it. Joining comes first.
 * - `reads`: in it with a read-only seat.
 * - `unlinked`: in a bridged room without being on the network behind it, so
 *   they read it, and the bridge takes no line from them.
 * - `posts`: in it and able to post. */
export type RoomPlace = "out" | "reads" | "unlinked" | "posts";
export function roomPlace(state: Pick<State, "dirs" | "members">, room: RoomConv): RoomPlace {
	if (room.membership.state !== "joined") return "out";
	if (room.membershipKind === "observer") return "reads";
	const you = state.dirs.get(room.dir)?.nick ?? "";
	return state.members.get(room.key)?.get(you)?.seat?.state === "rooms" ? "unlinked" : "posts";
}

/** Whether `conv`'s join ended and waits for the person's Retry joining. The
 * membership report marks it so (`membershipStatus`). A spent invitation is
 * not retried, nor is a private room that is gone from where it was, which
 * needs a new link. */
export function roomJoinStopped(conv: RoomConv): boolean {
	const stop = joinStop(conv);
	const gone = stop === NO_SUCH_ROOM || stop === ROOM_RETIRED;
	return stop != null && stop !== INVITATION_ENDED && !(gone && conv.held && conv.linkToken == null);
}
/** Whether `conv`'s join was refused because its invitation was spent, so
 * only a new invitation or link can bring it back. The membership report
 * marks it so (`membershipStatus`). */
export function roomInvitationEnded(conv: RoomConv): boolean {
	return joinStop(conv) === INVITATION_ENDED;
}
/** Whether Rooms is going back into `conv` by itself, with nothing for its
 * reader to do. */
export function roomReturning(conv: RoomConv): boolean {
	return conv.reconnect === "requested" && conv.membership.state !== "joined" && joinStop(conv) == null;
}
/** Whether a room whose invitation was spent can be entered by name instead:
 * its directory lists a room of that name that anyone may join. Only the
 * listing this page holds is read, so an unread directory answers no. */
export function spentInvitationListed(conv: RoomConv, dir: Pick<DirView, "liveRooms"> | undefined): boolean {
	if (!roomInvitationEnded(conv) || dir == null) return false;
	const named = [...dir.liveRooms.values()].filter((live) => live.name === conv.id);
	return named.length === 1 && named[0].offers != null;
}
/** Whether a room is being joined now. Its membership is sought until it is
 * held, but while its directory is not connected nothing is underway: the room
 * is waiting on that directory, and says so instead of showing progress. */
export function roomJoiningNow(conv: RoomConv, dirs: ReadonlyMap<DirId, DirView>): boolean {
	return roomJoiningOn(conv, dirs.get(conv.dir)?.session);
}
/** The same rule for a row that holds its directory's phase already. */
export function roomJoiningOn(conv: RoomConv, phase: SessionPhase | undefined): boolean {
	return conv.membership.state === "joining" && phase !== "disconnected";
}

export function setRoomPolicy(projection: PageProjection, key: string, policy: RoomPolicy): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	put(projection, { ...conv, policy, policyHeard: true });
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

/** Move room `key` to `next`, dropping what only its last membership held. A
 * room already there keeps the object, and so the seat, it has. */
export function setRoomMembership(projection: PageProjection, key: string, next: RoomMembership): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	const last = conv.membership;
	if (
		last.state === next.state &&
		(last.state !== "unavailable" || next.state !== "unavailable" ||
			(last.issue === next.issue && last.stopped === next.stopped))
	) return;
	if (next.state !== "joined") {
		retireRoomLineIds(projection, key);
		// A roster belongs to the membership that heard it. An ended one leaves
		// the row and pane with nobody to count.
		const { members } = projection.get();
		if (members.has(key)) {
			const rosters = new Map(members);
			rosters.delete(key);
			projection.set({ members: rosters });
		}
	}
	put(projection, { ...conv, membership: next });
}
