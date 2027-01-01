// How much of the rail a reader is looking at, as a list of questions about a
// row.
//
// The rail is a flat list of the rooms and direct lines this tab holds, in the
// order the reader made. A filter hides rows from that list and does nothing
// else. It never groups and it never reorders, because the order is the
// reader's and a grouping is a view somebody else chose for them.
//
// The questions are peers. A room is the first-class thing here, and each
// question asks about one property it has: what it is called, which directory
// it is on, who can get in, whether anything on it is waiting to be read. None
// of them is the axis the others hang off, so which directory a row is on is
// one question among them rather than the shape of the whole control.
//
// Adding another question means adding a line to `railCriteria`, and a field to
// `RailRow` when the question asks about something the row does not carry yet.
// `list_filter.ts` holds the answers and decides which rows they show.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import type { DirView } from "../state/rooms/directory.ts";
import type { DmConv, Invitation, RoomConv, Unread } from "../state/chat/conversation.ts";
import type { Criterion } from "../controls/list_filter.ts";
import {
	filterAccessLabel,
	filterCaughtUp,
	filterDirectoryLabel,
	filterNameLabel,
	filterNamePlaceholder,
	filterPrivate,
	filterPublic,
	filterUnread,
} from "../../../lib/text/rail.ts";

/** A row of the rail, reduced to the facts the questions ask about.
 *
 * Every kind of row the rail draws becomes one of these, so a question is
 * asked once and answered the same way whether it lands on a room, a direct
 * line, an invitation, or a directory with nothing open on it. */
export interface RailRow {
	/** The directory this row belongs to. */
	dir: DirId;
	/** What the row is called and what a reader would type while looking for it. */
	name: string;
	/** Whether the thing on this row can be reached by name or only by a
	 * reference somebody hands over. Null on a row the question does not apply
	 * to, such as a direct line, which is between two people rather than open
	 * or closed to a directory. */
	access: string | null;
	/** Whether anything on this row is waiting to be read. Null on a row with no
	 * conversation behind it, such as an invitation nobody has answered or a
	 * directory with nothing open on it. */
	unread: string | null;
}

/** How a conversation answers the question about being read.
 *
 * A rule still standing answers caught up. The rule is a marker left where the
 * reader last came in, so a row carrying one has been read and has nothing
 * waiting on it. Somebody asking the rail for unread rows is asking where
 * something is waiting for them, and a row they have already read would only
 * make that list one they have to check again. */
function unreadAnswer(unread: Unread): string {
	return unread.kind === "unread" ? "unread" : "caught-up";
}

/** The questions the rail puts to its rows.
 *
 * The single place a question joins. They are listed in the order the control
 * draws them, and that order carries no rank: a list has to be in some order,
 * and this one is only the order a reader reads them in.
 *
 * Every question is offered whatever this tab happens to hold. A tab on one
 * directory is still asked which directory, for the same reason a tab in one
 * room is still asked for a name: a question with one answer is a
 * question all the same, and taking it away means the control changes shape
 * under a reader as they join things. */
export function railCriteria(
	dirs: ReadonlyMap<DirId, DirView>,
	home: DirId | null,
): readonly Criterion<RailRow>[] {
	return [
		{
			kind: "text",
			id: "name",
			label: filterNameLabel,
			placeholder: filterNamePlaceholder,
			answer: (row) => row.name,
		},
		{
			kind: "choices",
			id: "directory",
			label: filterDirectoryLabel,
			choices: [...dirs.values()].map((dir) => ({
				value: dir.id as string,
				said: directoryName(dir.id, home),
			})),
			answer: (row) => row.dir as string,
		},
		{
			kind: "choices",
			id: "access",
			label: filterAccessLabel,
			choices: [
				{ value: "public", said: filterPublic },
				{ value: "private", said: filterPrivate },
			],
			answer: (row) => row.access,
		},
		{
			kind: "choices",
			id: "unread",
			label: filterUnread,
			choices: [
				{ value: "unread", said: filterUnread },
				{ value: "caught-up", said: filterCaughtUp },
			],
			answer: (row) => row.unread,
		},
	];
}

/** How many lines are waiting on this row, for the badge. Zero when caught up
 * or when the rule is still standing. */
export function unreadCount(unread: Unread): number {
	return unread.kind === "unread" ? unread.count : 0;
}

/** A room this tab is in. A private room has no name anybody can enter, so it
 * answers the access question the other way. */
export function roomRow(conv: RoomConv, unread: Unread): RailRow {
	return {
		dir: conv.dir,
		name: conv.id,
		access: conv.held ? "private" : "public",
		unread: unreadAnswer(unread),
	};
}

/** A direct line. It answers the access question with nothing, because a line
 * between two people is neither open nor closed to a directory. */
export function dmRow(conv: DmConv, unread: Unread): RailRow {
	return { dir: conv.dir, name: conv.id, access: null, unread: unreadAnswer(unread) };
}

/** A room somebody handed this tab and it has not answered yet. Private, since
 * a reference is the only way into it. */
export function inviteRow(invite: Invitation): RailRow {
	return { dir: invite.dir, name: invite.label, access: "private", unread: null };
}

/** A directory this tab is on with nothing open on it. It is named by the same
 * words its row draws, so looking for it by name finds it. */
export function dirRow(dir: DirView, home: DirId | null): RailRow {
	return { dir: dir.id, name: directoryName(dir.id, home), access: null, unread: null };
}
