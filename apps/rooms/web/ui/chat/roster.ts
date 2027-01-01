// Sort the roster once. Both the view and its arrival animations use this order.
import type { RoomMemberState, RoomRoster } from "../../../lib/room/presence.ts";
import { membersHere } from "../state/chat/conversation.ts";

type Row = [string, RoomMemberState];
const collator = new Intl.Collator();

/** The reader comes first, then online members, then offline members. */
export function rosterOf(members: RoomRoster, you: string): { rows: Row[]; online: number } {
	const mine = (name: string) => Number(name === you);
	const rows = [...members].sort((a, b) =>
		mine(b[0]) - mine(a[0]) ||
		Number(b[1].online) - Number(a[1].online) ||
		collator.compare(a[0], b[0])
	);
	return { rows, online: membersHere(members) };
}

/** The previous render already owns an immutable index of member names. */
export type RosterShown = { key: string | null; members: RoomRoster };

const none: readonly number[] = [];

/** Opening a room establishes a baseline. Its first list fills in together.
 * Later arrivals animate at their positions in the sorted list. */
export function arrivals(
	was: RosterShown | null,
	key: string | null,
	rows: readonly Row[],
): "fill" | readonly number[] {
	if (key == null || was?.key !== key || rows.length === 0) return none;
	if (was.members.size === 0) return "fill";
	let added: number[] | undefined;
	for (let at = 0; at < rows.length; at++) {
		if (!was.members.has(rows[at][0])) (added ??= []).push(at);
	}
	return added ?? none;
}
