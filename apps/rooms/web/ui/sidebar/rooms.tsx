// The rooms section's rows, and the list they make.
//
// Three kinds of row share this list because they are three kinds of somewhere
// you are: a room this tab is in, a room somebody handed it and it has not
// answered yet, and a directory it is on with nothing open. Its sibling
// dms.tsx holds the same for the direct lines, and the rail itself only decides
// which sections there are.

import { memo, useMemo } from "react";
import type { DirId } from "../rust/directory_id.ts";
import { CAUGHT_UP, type Conv, type Invitation, type RoomConv, type Unread } from "../state/chat/conversation.ts";
import { dirMarkIn, type DirView, saidSession } from "../state/rooms/directory.ts";
import { dirWhere } from "../content/text.ts";
import { nothingWhilePaused } from "../../../lib/text/directory.ts";
import { useRoomsState, useSessionPaused } from "../state/use_state.ts";
import { useAppActs } from "../state/app_acts.ts";
import { unreadCount } from "./filter.ts";
import { heldBack, nothingMatches } from "../../../lib/text/conversation.ts";
import { Empty, EmptyDirRow, InviteRow, PendingRow, RoomRow } from "./rows.tsx";
import { bridgedOrigin } from "../state/all.ts";
import { rowJoiningStatus, rowStopJoining } from "../../../lib/text/conversation.ts";
import { railReachingDirectory, railRoomsAppearHere } from "../../../lib/text/rail.ts";

/** The rooms this tab is in, across every directory, in the order it entered
 * them, and under them the directories it is on with nothing open.
 *
 * Insertion order and nothing else. Nobody else's activity can move a row, and
 * joining appends rather than inserting into the middle, so the list a reader
 * learned stays the list they have. The filter takes rows out of it and puts
 * them back, and that is all it does: a row hidden and shown again comes back
 * where it was.
 *
 * Every row says which directory it is on and wears that directory's color,
 * once there is more than one to tell apart, and says how that directory is
 * doing whenever it is not simply connected. The words are the row's own,
 * because the directory is a fact about the room rather than about where the
 * row happens to sit, and pressing them opens that directory. */
export function YourRooms(
	{
		convs,
		unreads,
		dirs,
		home,
		activeKey,
		empty,
		invites,
		shows,
		onPick,
		onAbout,
		onJoinOn,
		onTake,
		onDrop,
	}: {
		convs: ReadonlyMap<string, Conv>;
		unreads: ReadonlyMap<string, Unread>;
		dirs: ReadonlyMap<DirId, DirView>;
		home: DirId | null;
		activeKey: string | null;
		/** Rooms handed to this tab and not answered yet. */
		invites: readonly Invitation[];
		onTake: (id: string) => Promise<string>;
		onDrop: (id: string) => Promise<string>;
		/** Directories held with nothing open on them, listed under the rooms so a
		 * connection nobody can see is not a connection nobody can end. */
		empty: DirView[];
		/** Whether the reader is looking at this row. Every kind of row in the
		 * rail is asked the same way. */
		shows?: (row: RoomConv | Invitation | DirView) => boolean;
		onPick: (conv: RoomConv) => void;
		onAbout: (dir: DirId) => void;
		onJoinOn: (dir: DirId) => void;
	},
) {
	const rooms = useMemo(() => [...convs.values()].filter((conv) => conv.type === "room"), [convs]);
	const target = useRoomsState((state) => state.opening.get(null)?.target ?? null);
	const app = useAppActs();
	// A typed name is still discovery, even if a saved room has the same name.
	// Its temporary row cannot claim that conversation's identity before lookup.
	const pending = target?.kind === "room" ? target : null;
	const paused = useSessionPaused();
	const openingDirectory = useRoomsState((state) => state.openingDirectory);
	const unreadOf = (key: string) => unreads.get(key) ?? CAUGHT_UP;
	const held = shows ? invites.filter(shows) : invites;
	const open = shows ? rooms.filter(shows) : rooms;
	const bare = shows ? empty.filter(shows) : empty;
	const shown = activeKey == null ? undefined : convs.get(activeKey);
	const total = invites.length + rooms.length + empty.length;
	const hidden = total - held.length - open.length - bare.length;
	if (total === 0 && pending == null) {
		return (
			<Empty
				guidance={!paused && !openingDirectory}
				text={paused ? nothingWhilePaused : openingDirectory ? railReachingDirectory : railRoomsAppearHere}
			/>
		);
	}
	if (hidden === total && pending == null) {
		return <Empty text={nothingMatches} />;
	}
	return (
		<>
			{held.map((invite) => (
				<InviteRow
					key={invite.id}
					invite={invite}
					where={dirWhere(invite.dir, home, dirs)}
					onTake={onTake}
					onDrop={onDrop}
				/>
			))}
			{open.map((conv) => (
				<ListedRoom
					key={conv.key}
					conv={conv}
					unread={unreadCount(unreadOf(conv.key))}
					here={activeKey === conv.key}
					dirs={dirs}
					home={home}
					onPick={onPick}
					onAbout={onAbout}
				/>
			))}
			{pending != null && (
				<PendingRow
					name={pending.name}
					status={rowJoiningStatus}
					stop={rowStopJoining(pending.name)}
					onCancel={app.cancelConversationOpening}
				/>
			)}
			{bare.map((dir) => (
				<EmptyDirRow
					key={dir.id}
					dir={dir}
					home={home}
					mark={dirMarkIn(dir.id, home, dirs)}
					here={shown?.type === "directory" && shown.dir === dir.id}
					onJoinOn={onJoinOn}
					onAbout={onAbout}
				/>
			))}
			{hidden > 0 && <Empty text={heldBack(hidden)} />}
		</>
	);
}

// Derive the directory label and bridge details inside the memoized row.
// Filtering the rail leaves the inputs of every surviving row unchanged.
const ListedRoom = memo(function ListedRoom({ dirs, ...row }: {
	dirs: ReadonlyMap<DirId, DirView>;
	conv: RoomConv;
	home: DirId | null;
	unread: number;
	here: boolean;
	onPick: (conv: RoomConv) => void;
	onAbout: (dir: DirId) => void;
}) {
	const { conv, home } = row;
	const dir = dirs.get(conv.dir);
	return (
		<RoomRow
			{...row}
			where={dirWhere(conv.dir, home, dirs)}
			phase={saidSession(dir)}
			bridgedFrom={bridgedOrigin(dir, conv.publicationId)}
		/>
	);
});
