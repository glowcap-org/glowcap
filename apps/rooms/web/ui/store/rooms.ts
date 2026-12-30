// What this tab remembers about one room it is in.
//
// The module next door owns which conversations exist and how to find one.
// This owns what is true of a room once found: what its reader told the bridge
// behind it, what the room's policy and membership are, and which of its
// authorities this tab holds. Each is a small replace-if-changed write, because
// the projection rewrites a conversation object only when something actually
// moved and a needless rewrite re-renders a roster.

import type { RoomConv } from "../conversation.ts";
import type { PageProjection, State } from "./projection.ts";
import { getConv, put } from "./convs.ts";
import type { DirId, DirView, SessionPhase } from "../directory.ts";
import { retireRoomLineIds } from "./items.ts";
import type { RoomPolicy } from "../room_policy.ts";
import { INVITATION_ENDED, NO_SUCH_ROOM, ROOM_RETIRED } from "../../../lib/failure_data.ts";

/** Whether `conv`'s join ended and waits for the person's Retry joining. The
 * membership report marks it so (`membershipStatus`). A spent invitation is
 * not retried, nor is a private room that is gone from where it was, which
 * needs a new link. */
export function roomJoinStopped(conv: RoomConv): boolean {
	const gone = conv.joinStopped === NO_SUCH_ROOM || conv.joinStopped === ROOM_RETIRED;
	return conv.joinStopped != null && conv.joinStopped !== INVITATION_ENDED &&
		!(gone && conv.held && conv.linkToken == null);
}
/** Whether `conv`'s join was refused because its invitation was spent, so
 * only a new invitation or link can bring it back. The membership report
 * marks it so (`membershipStatus`). */
export function roomInvitationEnded(conv: RoomConv): boolean {
	return conv.joinStopped === INVITATION_ENDED;
}
/** Whether Rooms is going back into `conv` by itself, with nothing for its
 * reader to do. */
export function roomReturning(conv: RoomConv): boolean {
	return conv.reconnect === "requested" && conv.membership !== "joined" && conv.joinStopped == null;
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
	return conv.membership === "joining" && phase !== "disconnected";
}

/** Mark the join of room `key` ended, for the failure `code` or for one that
 * has none, with `said` as the words its reader sees. */
export function stopRoomJoin(projection: PageProjection, key: string, code: string, said: string): void {
	settleMembership(projection, key, { membership: "unavailable", membershipIssue: said, joinStopped: code });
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
		if (conv.membership === "unavailable") continue;
		return true;
	}
	return false;
}

export function setRoomMembership(
	projection: PageProjection,
	key: string,
	membership: RoomConv["membership"],
	issue = "",
	seat?: string,
): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room" || (conv.membership === membership && conv.membershipIssue === issue)) return;
	settleMembership(projection, key, {
		membership,
		membershipIssue: membership === "unavailable" ? issue : "",
		seat: membership === "joined" && seat != null ? { key: seat } : undefined,
	});
}

/** Put room `key` where `next` says, dropping what only its last membership
 * held. */
function settleMembership(
	projection: PageProjection,
	key: string,
	next: Pick<RoomConv, "membership" | "membershipIssue" | "joinStopped" | "seat">,
): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	if (
		conv.membership === next.membership && conv.membershipIssue === next.membershipIssue &&
		conv.joinStopped === next.joinStopped
	) return;
	if (next.membership !== "joined") {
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
	put(projection, { ...conv, joinStopped: undefined, seat: undefined, ...next });
}
