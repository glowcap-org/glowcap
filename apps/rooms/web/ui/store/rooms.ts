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
import { roomAuthorityToken } from "../application.ts";
import type { RoomPolicy } from "../room_policy.ts";
import { INVITATION_ENDED, JOIN_UNCERTAIN } from "../../../lib/failure_data.ts";
import { failureSaid } from "../../../lib/text/failure.ts";

/** Whether `conv`'s join ended with an unknown outcome and waits for the
 * person's Retry joining. The membership report marks it so
 * (`membershipStatus`), whatever the room's privacy, link, or seat. */
export function roomJoinUncertain(conv: RoomConv): boolean {
	return conv.membership === "unavailable" && conv.membershipIssue === failureSaid(JOIN_UNCERTAIN);
}
/** Whether `conv`'s join was refused because its invitation was spent, so
 * only a new invitation or link can bring it back. The membership report
 * marks it so (`membershipStatus`). */
export function roomInvitationEnded(conv: RoomConv): boolean {
	return conv.membership === "unavailable" && conv.membershipIssue === failureSaid(INVITATION_ENDED);
}
/** Whether Rooms is going back into `conv` by itself, with nothing for its
 * reader to do. */
export function roomReturning(conv: RoomConv): boolean {
	return conv.reconnect === "requested" && conv.membership !== "joined" && !roomJoinUncertain(conv) &&
		!roomInvitationEnded(conv);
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

export function setRoomPolicy(projection: PageProjection, key: string, policy: RoomPolicy, name?: string): void {
	const conv = getConv(projection, key);
	if (conv?.type !== "room") return;
	put(projection, { ...conv, policy, policyHeard: true, ...(name == null ? {} : { id: name }) });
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
	if (membership !== "joined") {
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
	put(projection, {
		...conv,
		membership,
		membershipIssue: membership === "unavailable" ? issue : "",
		seat: membership === "joined" && seat != null ? { key: seat } : undefined,
	});
}

/** The token a bearer string is kept as here. The store never holds the
 * string itself: a token says an authority is held and tells one from
 * another, and that is all a row needs to draw. */
export function authorityToken(bearer: string): string {
	return roomAuthorityToken(bearer);
}

export function dropRoomManager(projection: PageProjection, key: string, token: string): boolean {
	const conv = getConv(projection, key);
	if (conv?.type !== "room" || conv.managerToken == null || conv.managerToken !== token) return false;
	const { managerToken: _manager, ...withoutManager } = conv;
	put(projection, withoutManager);
	return true;
}

/** Mint the identity for a room this tab holds a reference to.
 *
 * A private room is not named by anything anybody could look up, so exactly
 * like an introduced direct line, its conversation is keyed by the holding
 * rather than by what the room is called. */
export function heldRoomKey(projection: PageProjection): string {
	return projection.nextHeldRoom();
}
