// The direct-message section's rows, and the list they make.
//
// A direct line is between two people on one directory, and everything here is
// about saying which two and which one: a name may be granted twice on two
// directories and mean two people, so a row wears its directory as a colour and
// says it in words. Its sibling rooms.tsx holds the same for the rooms section,
// and the rail itself only decides which sections there are.

import { memo, useMemo } from "react";
import { directoryName } from "../state/rooms/directory_name.ts";
import { type DirId, dirId } from "../rust/directory_id.ts";
import { dmMarkTitle, dmRemove, dmSectionTitle } from "../../../lib/text/controls.ts";
import {
	dmJoinARoomFirst,
	dmJoinFirstAction,
	dmJoinFirstTail,
	dmMemberNamePlaceholder,
	dmMessageAMember,
	dmOnDirectory,
	dmOpen,
	dmOpenClosed,
	dmOpenReconnect,
	dmRemoveSaid,
	dmStart,
	railClosed,
	railClosedTitle,
	railIn,
	railReconnectTitle,
} from "../../../lib/text/rail.ts";
import { rowOpeningStatus, rowStopOpening } from "../../../lib/text/conversation.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { usePeerAway, useRoomsState, useSessionPaused, useSessionPermission } from "../state/use_state.ts";
import { NO_MEMBERS } from "../state/store.ts";
import { MAX_NICK } from "../../../lib/generated/application_data.ts";
import { DirectAvatar } from "../controls/Avatar.tsx";
import { Button } from "../controls/Button.tsx";
import { Icon } from "../controls/icons.tsx";
import { dirCaptionSaid, dirStanding, dirWhere } from "../content/text.ts";
import { nothingWhilePaused } from "../../../lib/text/directory.ts";
import { CAUGHT_UP, type Conv, type DmConv, type Unread } from "../state/chat/conversation.ts";
import type { RoomRoster } from "../../../lib/room/presence.ts";
import { directPeer, type DirView, saidSession } from "../state/rooms/directory.ts";
import { unreadCount } from "./filter.ts";
import { useLeaveConversation } from "../rooms/leaving.ts";
import { heldBack, nothingMatches } from "../../../lib/text/conversation.ts";
import { Empty, PendingRow, RowClose, RowStop } from "./rows.tsx";
import { RailSection } from "./Section.tsx";
import type { AddField } from "./NamePanel.tsx";

type JoinPanel = Pick<AddField, "id" | "open" | "onOpen">;

const DmRow = memo(function DmRow(
	{ conv, unread, dirs, home, here, stopOpening, onOpen, onAbout }: {
		conv: DmConv;
		unread: Unread;
		dirs: ReadonlyMap<DirId, DirView>;
		/** The directory this page came from, so the caption can name the one this
		 * line was introduced on even where the drawn line has nothing worth
		 * naming. */
		home: DirId | null;
		here: boolean;
		/** Stops the new conversation this row waits on, while one is under way. */
		stopOpening: (() => void) | null;
		onOpen: (key: string) => void;
		onAbout: (dir: DirId) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const dir = dirs.get(conv.dir);
	const peer = directPeer(dir, conv.id, conv.peerRegistrationId);
	const where = dirWhere(conv.dir, home, dirs);
	const phase = saidSession(dir);
	// Presence writes the members map and not the conversation, so each row
	// reads its own peer's word and a join elsewhere redraws no other row.
	const away = usePeerAway(conv);
	// How the directory that introduced this line is doing, and empty while it is
	// connected. A line reached through a directory that is not connected is a
	// line this reader cannot use, which is a fact about this row.
	const standing = dirStanding(phase);
	// Every trailing mark hangs off one group, because the close button takes the
	// whole group's slot rather than a slot of its own.
	//
	// A row whose connection ended wears a room's state badge: the arrow while
	// this reader can reconnect to the same person, and the word once they have left
	// for good. While the directory cannot say which, the line under the row says
	// how the directory is doing and the badge waits.
	//
	// The close button is on every conversation, not only the one on screen: the
	// room you are in can be left while you are reading a direct message, and the
	// reverse has to be true too.
	const { state } = conv.line;
	const closed = state === "closed";
	const online = peer === "here" && phase === "connected";
	const again = canInteract &&
		(state === "uncertain" || closed && online);
	const ended = closed && peer === "left";
	// Choosing a new conversation gives up the one on its way, so that row holds
	// still. A reconnect carries on, and its row leads back to it.
	const acts = useSessionActs();
	const reconnecting = useRoomsState((page) => state !== "live" && page.opening.has(conv.key));
	const stop = reconnecting ? () => acts.stopReconnect(conv.key) : stopOpening;
	const lineMark = stop !== null
		? null
		: again
		? (
			<span className="row-state" data-arrival="fade" title={railReconnectTitle}>
				<Icon name="retry" size={12} />
			</span>
		)
		: ended
		? <span className="row-state" data-arrival="fade" title={railClosedTitle}>{railClosed}</span>
		: state === "live"
		? (
			<span className="lock" title={dmMarkTitle}>
				<Icon name="lock" size={12} />
			</span>
		)
		: null;
	const closing = useLeaveConversation(conv);
	return (
		<li
			className={(here ? "here" : "") + (online ? "" : " off") +
				(closed ? " closed" : "") + (ended ? " ended" : "") + (stop === null ? "" : " room-pending")}
			aria-busy={stop !== null || undefined}
			data-dir={where.mark}
		>
			<button
				type="button"
				className="dm-open"
				aria-label={(again ? dmOpenReconnect : ended ? dmOpenClosed : dmOpen)(
					conv.id,
				) +
					(where.name === null ? "" : dmOnDirectory(where.name))}
				aria-disabled={stopOpening !== null || undefined}
				onClick={() => {
					if (stopOpening === null) onOpen(conv.key);
				}}
			>
				{
					/* Seeded by the name alone, deliberately: the same person must wear
					   the same tint here and in the log, and the log knows only the name.
					   Which directory they are on is carried by the ring around this chip
					   and by the line under it, so two people holding one nickname on two
					   directories are still told apart, by the two channels that mean
					   that, rather than by a fill that would then disagree with the
					   conversation it opens. */
				}
				{stop !== null
					? <span className="room-progress" aria-hidden="true" />
					: <DirectAvatar conv={conv} online={online} away={away} />}
				{
					/* Titled like a room's name, because it truncates like one. The row's
				    own label carries the whole name for a reader who is listening. A
				    reader who is looking had nothing. */
				}
				<span className="rname" title={conv.id}>{conv.id}</span>
				<span className="dm-marks">
					{lineMark}
					{unread.kind === "unread" && <span className="rcount">{unreadCount(unread)}</span>}
				</span>
			</button>
			{stop !== null && (
				<span className={where.name === null ? "unseen" : "rwhere rwhere-status"} role="status">
					{rowOpeningStatus}
				</span>
			)}
			{stop === null && (where.name !== null || standing !== "") && (
				// Beside the row's button rather than inside it, and the same control a
				// room row carries: a person's directory is as worth asking about as a
				// room's, and one shape for both means one rule places both. How that
				// directory is doing rides the same line for the same reason.
				<Button
					variant="caption"
					className="rwhere"
					data-arrival="fade"
					title={where.name ?? undefined}
					aria-label={dirCaptionSaid(directoryName(conv.dir, home), phase)}
					onClick={() => onAbout(conv.dir)}
				>
					<Icon name="directory" size={12} />
					{where.name !== null && <span className="rwhere-said">{railIn} {where.name}</span>}
					{standing !== "" && <span className="rwhere-how">{standing}</span>}
				</Button>
			)}
			{stop !== null
				? <RowStop label={rowStopOpening(conv.id)} onCancel={stop} />
				: canInteract && <RowClose title={dmRemove} said={dmRemoveSaid(conv.id)} closing={closing} />}
		</li>
	);
});

/** Every direct line this tab has open, by name, which is the order this list
 * has always used and the only one a reader can predict for a set they did not
 * choose the arrival order of.
 *
 * A row says which directory introduced it and wears that directory's color,
 * once there is more than one to tell apart, because the counterparty is a
 * nickname and a nickname is one directory's to grant and reclaim. It says how
 * that directory is doing whenever it is not simply connected, because the line
 * is reached through it.
 *
 * The filter takes rows out of this list and puts them back, and does nothing
 * else to it: what is left is still by name, in the order it has always been
 * in. */
function DmRows(
	{ convs, unreads, activeKey, inARoom, dirs, home, roomPanel, shows, onOpen, onAbout }: {
		convs: ReadonlyMap<string, Conv>;
		unreads: ReadonlyMap<string, Unread>;
		activeKey: string | null;
		/** Whether this tab is in any room at all. A direct line starts from a
		 * roster, so which room it came from does not matter here, only that
		 * there is one. */
		inARoom: boolean;
		/** Every directory, because whether a peer is reachable is one directory's
		 * answer: the same nick on another directory is a different person, and a
		 * merged set of reachable names would say the wrong one is online. */
		dirs: ReadonlyMap<DirId, DirView>;
		home: DirId | null;
		roomPanel: JoinPanel;
		/** Whether the reader is looking at this row. The same question the
		 * rooms list is asked, so one answer covers the whole rail. */
		shows?: (row: DmConv) => boolean;
		onOpen: (key: string) => void;
		onAbout: (dir: DirId) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const paused = useSessionPaused();
	const unreadOf = (key: string) => unreads.get(key) ?? CAUGHT_UP;
	const rows = useMemo(() =>
		[...convs.values()]
			.filter((c) => c.type === "dm")
			.sort((a, b) => a.id.localeCompare(b.id)), [convs]);
	const open = shows ? rows.filter(shows) : rows;
	const hidden = rows.length - open.length;
	const target = useRoomsState((state) => {
		const shown = state.opening.get(null)?.target;
		return shown?.kind === "direct" ? shown : null;
	});
	const app = useAppActs();
	// A nickname granted again is somebody else, so the registration being
	// reached names the row, and the name does when nothing says which it is.
	const reached = target === null
		? undefined
		: dirs.get(dirId(target.directory))?.dmablePeers.get(target.peer.toLowerCase())?.registrationId;
	const drawn = target === null
		? undefined
		: open.find((conv) =>
			conv.dir === target.directory && conv.id.toLowerCase() === target.peer.toLowerCase() &&
			(reached === undefined || conv.peerRegistrationId === reached)
		);
	const opening = drawn === undefined ? target?.peer ?? null : null;
	if (rows.length === 0 && opening === null) {
		if (!paused && !inARoom && canInteract) {
			return (
				<Empty
					guidance
					text={
						<>
							<Button
								variant="link"
								className="inline-link"
								aria-controls={roomPanel.id}
								aria-expanded={roomPanel.open}
								onClick={() => roomPanel.onOpen(!roomPanel.open)}
							>
								{dmJoinFirstAction}
							</Button>
							{dmJoinFirstTail}
						</>
					}
				/>
			);
		}
		return (
			<Empty
				guidance={!paused}
				text={paused ? nothingWhilePaused : inARoom ? dmMessageAMember : dmJoinARoomFirst}
			/>
		);
	}
	if (hidden === rows.length && opening === null) {
		return <Empty text={nothingMatches} />;
	}
	const drawnRows = open.map((conv) => (
		<DmRow
			key={conv.key}
			conv={conv}
			unread={unreadOf(conv.key)}
			dirs={dirs}
			home={home}
			here={conv.key === activeKey}
			stopOpening={conv === drawn && conv.line.state !== "live" ? app.cancelConversationOpening : null}
			onOpen={onOpen}
			onAbout={onAbout}
		/>
	));
	if (opening !== null) {
		// In the place its own row will take, so the list holds still when it opens.
		drawnRows.splice(
			open.filter((conv) => conv.id.localeCompare(opening) < 0).length,
			0,
			<PendingRow
				key="opening"
				name={opening}
				status={rowOpeningStatus}
				quiet={target === null || dirWhere(dirId(target.directory), home, dirs).name === null}
				stop={rowStopOpening(opening)}
				onCancel={app.cancelConversationOpening}
			/>,
		);
	}
	return (
		<>
			{drawnRows}
			{hidden > 0 && <Empty text={heldBack(hidden)} />}
		</>
	);
}

/** Names this tab's rosters can finish a new direct line with: reachable on
 * their directory, spelled as granted, never the reader. */
function dmNameOffers(
	convs: ReadonlyMap<string, Conv>,
	dirs: ReadonlyMap<DirId, DirView>,
	members: ReadonlyMap<string, RoomRoster>,
): string[] {
	const names = new Map<string, string>();
	for (const conv of convs.values()) {
		if (conv.type !== "room") continue;
		const dir = dirs.get(conv.dir);
		if (dir === undefined) continue;
		for (const name of (members.get(conv.key) ?? NO_MEMBERS).keys()) {
			const key = name.toLowerCase();
			if (key === dir.saidNick.toLowerCase()) continue;
			if (!dir.dmablePeers.has(key)) continue;
			names.set(key, name);
		}
	}
	return [...names.values()];
}

/** The rail's direct-message list and its "+" field. Presence belongs here,
 * not on the rail shell: a join in one room should not rebuild the rooms list. */
export function DirectMessages(
	{
		roomPanel,
		convs,
		unreads,
		activeKey,
		inARoom,
		dirs,
		home,
		shows,
		open,
		onOpen,
		onSubmit,
		onSelect,
		onAbout,
	}: {
		roomPanel: JoinPanel;
		convs: ReadonlyMap<string, Conv>;
		unreads: ReadonlyMap<string, Unread>;
		activeKey: string | null;
		inARoom: boolean;
		dirs: ReadonlyMap<DirId, DirView>;
		home: DirId | null;
		shows?: (row: DmConv) => boolean;
		open: boolean;
		onOpen: (shown: boolean) => void;
		onSubmit: (name: string) => void;
		onSelect: (key: string) => void;
		onAbout: (dir: DirId) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	// A closed field needs neither roster updates nor a cache of names.
	const members = useRoomsState((state) => open ? state.members : null);
	const offers = useMemo(() => members == null ? undefined : dmNameOffers(convs, dirs, members), [
		convs,
		dirs,
		members,
	]);
	return (
		<RailSection
			className="dms"
			title={dmSectionTitle}
			listId="dmList"
			field={{
				id: "newDm",
				open,
				label: dmStart,
				placeholder: dmMemberNamePlaceholder,
				max: MAX_NICK,
				noun: "name",
				canAdd: canInteract && inARoom,
				offers,
				sigil: "@",
				onOpen,
				onSubmit,
			}}
		>
			<DmRows
				roomPanel={roomPanel}
				convs={convs}
				unreads={unreads}
				activeKey={activeKey}
				inARoom={inARoom}
				dirs={dirs}
				home={home}
				shows={shows}
				onOpen={onSelect}
				onAbout={onAbout}
			/>
		</RailSection>
	);
}
