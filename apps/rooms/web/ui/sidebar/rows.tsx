// Rows in the rooms rail: a room you are in, a directory with nothing open,
// an invitation waiting, and the mark that ends a row.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import type { ReactNode } from "react";
import { ActionFeedback, useActionCooldown } from "../controls/ActionFeedback.tsx";
import { joinRefusalKeys } from "../state/joining/admission_feedback.ts";
import { Said } from "../controls/Said.tsx";
import { busyPress, PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { type DirView, saidSession, type SessionPhase } from "../state/rooms/directory.ts";
import { type Invitation, peopleHere, type RoomConv } from "../state/chat/conversation.ts";
import { type RoomWay, roomWay } from "../state/rooms/rooms.ts";
import { useConversationMembers, useRoomPlace, useSessionPermission } from "../state/use_state.ts";
import { invitationDeclineRefused, invitationTakeRefused, leaveRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useLeavePage } from "../behavior/commitment.tsx";
import { onOperations } from "../state/operations/address.ts";
import { dirCaptionSaid, dirStanding, type DirWhere, phaseWord, roomCalled } from "../content/text.ts";
import { Icon } from "../controls/icons.tsx";
import { roomMarkGlyph } from "../rooms/room_mark.tsx";
import { roomPreset } from "../state/rooms/room_policy.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { RollingCount } from "../controls/RollingCount.tsx";
import { type ActionRun, useAsyncAction } from "../behavior/async_action.ts";
import { Button } from "../controls/Button.tsx";
import {
	directoryLeaveLabel,
	rowBridged,
	rowBridgedFrom,
	rowDeclineInvitation,
	rowDeclineTitle,
	rowDirectoryPhase,
	rowJoining,
	rowJoiningStatus,
	rowJoinRoomOn,
	rowJoinStatus,
	rowLeave,
	rowNotJoined,
	rowOpen,
	rowPrivateRoom,
	rowRestoreStatus,
	rowRetryStatus,
	rowTakeInvitation,
	rowTakingInvitation,
} from "../../../lib/text/conversation.ts";
import { railFrom, railIn, railLeave, railNoRoomsYet } from "../../../lib/text/rail.ts";
import { classNames } from "../controls/classes.ts";
import { useTextArrival } from "../behavior/text_arrival.ts";

export function Empty({ text, guidance }: { text: ReactNode; guidance?: boolean }) {
	const row = useTextArrival<HTMLLIElement>(text, true);
	return <li className={classNames("empty", guidance && "guidance")} ref={row}>{text}</li>;
}

/** Longer than the gap a system counts as one double press. */
const DOUBLE_PRESS_MS = 1_000;

/** Where the keyboard goes when a row's Stop goes: the row's own button, else
 * the next row's, else the list's. */
function focusBeside(stop: HTMLElement): void {
	const row = stop.closest("li");
	const list = row?.parentElement;
	const next = [row, row?.nextElementSibling, row?.previousElementSibling, list?.parentElement]
		.map((place) => [...place?.querySelectorAll("button") ?? []].find((button) => button !== stop));
	next.find((button) => button != null)?.focus();
}

/** When a row's Stop was last pressed, on the clock events carry. */
let stoppedAt = -Infinity;

/** Stops the conversation a row is opening, in the slot its close takes. */
export function RowStop({ label, onCancel }: { label: string; onCancel: () => void }) {
	return (
		<IconButton
			className="room-leave"
			icon="close"
			label={label}
			size="small"
			variant="ghost"
			onClick={(event) => {
				// A press from the keyboard counts no clicks.
				if (event.detail === 0) focusBeside(event.currentTarget);
				stoppedAt = event.timeStamp;
				onCancel();
			}}
		/>
	);
}

/** A conversation on its way, before a lookup or an admission has produced its
 * own row. Both lists draw it, and the reader can stop it from either. */
export function PendingRow({ name, status, quiet, stop, onCancel }: {
	name: string;
	/** What is happening to it, under its name. */
	status: string;
	/** The row it becomes has no line under its name, so the status is only
	 * spoken and the rows below hold still. The ring shows it. */
	quiet?: boolean;
	/** What the stop button is called. */
	stop: string;
	onCancel: () => void;
}) {
	return (
		<li className="room-pending" data-arrival="rise" aria-busy="true">
			<div className="room-open">
				<span className="hash room-progress" aria-hidden="true" />
				<span className="rname" title={name}>{name}</span>
			</div>
			<span className={quiet ? "unseen" : "rwhere rwhere-status"} role="status">{status}</span>
			<RowStop label={stop} onCancel={onCancel} />
		</li>
	);
}

/** The mark that ends a row, in the slot the row's badge otherwise fills. Both
 * lists carry one and they differ only in what they are called.
 *
 * Leaving is ordinary and reversible, so the mark wears the quiet ink. The one
 * exception is `oneWay`, a leave that cannot be walked back: it keeps the
 * danger tone, on the same condition the spoken label already warns about. */
export function RowClose(
	{ title, said, oneWay, disabled, closing }: {
		title: string;
		said: string;
		oneWay?: boolean;
		disabled?: boolean;
		/** The row's own run of its leave. The row stays until the leave lands, so
		 * the × draws it busy or refused and does not ask a second time. */
		closing: ActionRun<[]>;
	},
) {
	return (
		<>
			<IconButton
				className="room-leave"
				icon="close"
				label={said}
				size="small"
				variant="ghost"
				tone={oneWay ? "danger" : "neutral"}
				title={title}
				busy={closing.busy}
				disabled={disabled}
				onClick={(e) => {
					e.stopPropagation();
					// The second click of a double press on Stop can land here once that
					// row has gone, and must not leave another.
					if (e.detail > 1 && e.timeStamp - stoppedAt < DOUBLE_PRESS_MS) return;
					void closing.run();
				}}
			/>
			{closing.why !== "" && <Said kind="failure" className="row-failure">{closing.why}</Said>}
		</>
	);
}

/** What a row says of a room its reader is not in. One waiting for its
 * directory says so on the line under the name. */
const ROW_SAID: Record<Exclude<RoomWay, "away">, string> = {
	joining: rowJoiningStatus,
	join: rowJoinStatus,
	retry: rowRetryStatus,
	access: rowRestoreStatus,
};

/** One room this tab is in.
 *
 * The rail lists the rooms you hold, not the rooms a directory advertises. Those
 * are two different things, and rendering the second while inferring the first
 * from it is what made this list a catalogue that reordered itself under the
 * pointer whenever a stranger joined something. The catalogue has its own
 * surface. What is left here is short, stable, and yours.
 *
 * The badge is unread, for the same reason: a head-count is somebody else's
 * activity, and nothing on this list should move or change because of it. */
export function RoomRow(
	{ conv, unread, here, where, home, phase, bridgedFrom, onPick, onLeave, onAbout }: {
		conv: RoomConv;
		/** Where a bridged room's channel lives, or null for every other room:
		 * a fact about the row, said in words and in its label. The bridge's own
		 * badge on `conv.bridge` names the service. This names where it reaches. */
		bridgedFrom: string | null;
		unread: number;
		here: boolean;
		/** Which directory this room is in, as words and as the color beside
		 * them, or nothing at all while this tab holds one directory and saying
		 * so would be noise. The words are drawn on the row as well as spoken in
		 * its label, and the color is only the glance, so `DirWhere` is what
		 * keeps a color from ever being the whole of what a reader is given. */
		where: DirWhere;
		/** The directory this page came from, so the caption can name the one this
		 * room is on even where the drawn line has nothing worth naming. */
		home: DirId | null;
		phase: SessionPhase;
		onPick: (conv: RoomConv) => void;
		onLeave: (key: string) => void | Promise<void>;
		onAbout: (dir: DirId) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const directory = where.name;
	const leaving = useAsyncAction(
		async () => await onLeave(conv.key),
		useLateRefusal((why) => leaveRefused(roomCalled(conv.id, conv.held), why)),
	);
	const feedback = joinRefusalKeys(conv.dir, conv.id);
	// A directory's wait holds the row it is said on. Another room's row stays
	// open, and pressing it brings the wait there.
	const target = { directory: conv.dir, room: conv.id };
	const cooldown = useActionCooldown(feedback, target);
	const place = useRoomPlace(conv);
	const way = place == null ? null : roomWay(place);
	const waiting = cooldown > 0 && way != null;
	const people = peopleHere(conv, useConversationMembers(conv.key));
	// How the directory serving this room is doing, and empty while it is
	// connected. A room you cannot reach is a fact about this row, so it is said
	// here rather than once for a page that may be holding rooms on a directory
	// with nothing wrong with it.
	const standing = dirStanding(phase);
	const joiningNow = way === "joining";
	const joining = useProgress(joiningNow, PRESENTATION.connection, conv.key);
	// The row opens the room and carries a second control beside it to leave.
	// Both are real buttons: an interactive control nested inside another is a
	// structure no assistive software can read out.
	//
	// Leaving lives in the badge's slot, so the row gives up no width to hold it
	// and no name is cut short for a mark that is not showing.
	const inDir = directory === null ? "" : " in " + directory;
	// The written phrase, never the raw token: a row that read out
	// ", directory reconnecting" was saying a word nothing else on the page says.
	const unwell = phase === "connected" ? "" : rowDirectoryPhase(phaseWord(phase));
	// The sigil belongs in the spoken name too. The row draws it, the header
	// draws it, and a reader who hears "annex" where everyone else reads "#annex"
	// is being told about a different thing. A private room has no hash-name, so
	// what is spoken is the label; the lock is drawn, and ", a private room"
	// carries the rest.
	const named = roomCalled(conv.id, conv.held);
	// The badge answers whichever question is live. Unread is the urgent one and
	// takes the slot when there is any; otherwise the slot says how many people
	// are in there. A reader glances at that count to decide where to go next.
	//
	// The count is free to show because nothing sorts by it. Sorting by it would
	// let a stranger joining anywhere walk the rows out from under the pointer.
	// That is a property of the ordering, not of the number.
	const membership = way == null || way === "away" || (joiningNow && !joining)
		? ""
		: joining
		? rowJoining
		: rowNotJoined;
	const bridgeSaid = conv.bridge !== undefined && bridgedFrom !== null
		? rowBridged(conv.bridge.badge, bridgedFrom)
		: bridgedFrom !== null
		? rowBridgedFrom(bridgedFrom)
		: "";
	const said = (here ? named : rowOpen(named)) + (conv.held ? rowPrivateRoom : "") + inDir +
		bridgeSaid +
		(unread > 0 ? ", " + unread + " unread" : people > 0 ? ", " + people + " in the room" : membership) + unwell;
	return (
		<li
			className={classNames(here && "here", conv.held && "held", `membership-${conv.membership.state}`)}
			data-dir={where.mark}
		>
			<button
				type="button"
				className="room-open"
				aria-label={said}
				aria-current={here ? "page" : undefined}
				aria-disabled={waiting || undefined}
				onClick={() => waiting || onPick(conv)}
			>
				<span className={joining ? "hash room-progress" : "hash"} aria-hidden="true">
					{joining ? null : roomMarkGlyph(roomPreset(conv.policy), 13)}
				</span>
				<span className="rname" title={conv.id}>
					<span className="rname-text">{conv.id}</span>
					{conv.bridge !== undefined && <span className="chip bridge-chip">{conv.bridge.badge}</span>}
				</span>
				{unread > 0 ? <span className="rcount unread">{unread}</span> : people > 0
					? (
						<span className="rcount">
							<RollingCount count={people} of={conv.key} />
						</span>
					)
					: way != null && way !== "away" && (!joiningNow || joining)
					? (
						<span className="rcount" data-arrival="fade">
							{ROW_SAID[way]}
						</span>
					)
					: null}
			</button>
			{(directory !== null || standing !== "") && (
				// A sibling of the row's own button, never inside it: a control within
				// a control is a shape no assistive software can announce, and this one
				// goes somewhere different from the row it sits under. It is where a
				// reader opens this directory, which belongs on the row because the
				// directory is a fact about the room rather than about a box the room
				// was put in.
				//
				// How that directory is doing goes on the same line for the same
				// reason, and is what brings the line out while this tab holds one
				// directory: naming the only directory there is would be noise, and a
				// room a reader cannot reach never is.
				<Button
					variant="caption"
					className="rwhere"
					data-arrival="fade"
					title={directory ?? undefined}
					aria-label={dirCaptionSaid(directoryName(conv.dir, home), phase)}
					onClick={() => onAbout(conv.dir)}
				>
					<Icon name="directory" size={12} />
					{directory !== null && <span className="rwhere-said">{railIn} {directory}</span>}
					{standing !== "" && <span className="rwhere-how">{standing}</span>}
				</Button>
			)}
			{way != null && <ActionFeedback action={feedback} target={target} />}
			{canInteract && (
				<RowClose
					title={railLeave}
					said={rowLeave(named, inDir, conv.held)}
					oneWay={conv.held}
					closing={leaving}
				/>
			)}
		</li>
	);
}

/** A room somebody handed this tab, waiting to be taken up or let go.
 *
 * Above the rooms, and only while there are any: it is the one row in the rail
 * that is asking rather than telling, and a reader who has none should see no
 * trace of the idea.
 *
 * Which directory the offer arrived on matters here as much as it does on a
 * room: the same person may be reachable on two of them and mean two people,
 * and taking the offer up puts this reader in a room on one of them. So its
 * label names the directory it arrived on and it wears that directory's
 * color. */
export function InviteRow(
	{ invite, where, onTake, onDrop }: {
		invite: Invitation;
		where: DirWhere;
		onTake: (id: string) => Promise<string>;
		onDrop: (id: string) => Promise<string>;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	// The row says one refusal at a time: the last act's.
	const take = useAsyncAction(() => {
		drop.clear();
		return onTake(invite.id);
	}, useLateRefusal((why) => invitationTakeRefused(invite.label, why)));
	const drop = useAsyncAction(() => {
		take.clear();
		return onDrop(invite.id);
	}, useLateRefusal((why) => invitationDeclineRefused(invite.label, why)));
	// The room opens once it answers, so what that drops is asked about first.
	const leavePage = useLeavePage();
	const accept = () => onOperations() ? void take.run() : leavePage(() => void take.run());
	const taking = take.busy;
	const progress = useProgress(taking);
	const onDir = where.name === null ? "" : " on " + where.name;
	return (
		<li className="inviterow" data-dir={where.mark}>
			<button
				type="button"
				className="room-open"
				aria-label={progress
					? rowTakingInvitation(invite.from, invite.label, onDir)
					: rowTakeInvitation(invite.from, invite.label, onDir)}
				data-busy={progress || undefined}
				{...busyPress(taking, !canInteract || drop.busy, accept)}
			>
				<span className="hash" aria-hidden="true">
					<Icon name="lock" size={13} />
				</span>
				<span className="rname" title={invite.label}>{invite.label}</span>
				<span className="rcount invited">{railFrom} {invite.from}</span>
			</button>
			{canInteract && (
				<RowClose
					title={rowDeclineTitle(invite.label)}
					said={rowDeclineInvitation(invite.from, invite.label, onDir)}
					disabled={taking}
					closing={drop}
				/>
			)}
			{take.why !== "" && <Said kind="failure" className="row-failure">{take.why}</Said>}
		</li>
	);
}

/** A directory this tab is on with nothing open on it.
 *
 * The same row a room gets, because it is the same kind of thing: somewhere you
 * are. Its mark is the directory glyph rather than a room's sigil, and the line
 * under it says why it is here rather than naming the directory again, because
 * the name is the row's own words above it. The way out gives the whole
 * directory back instead of one room. Each control goes where its words point:
 * the row names the directory and opens it, as a room's row opens the room, and
 * the line that says no room is open here opens the join card already aimed
 * here. While the directory has a standing to report, the line says that and
 * opens the directory, as the same line does on every other row. */
export function EmptyDirRow(
	{ dir, home, mark, here, onJoinOn, onLeave, onAbout }: {
		dir: DirView;
		home: DirId | null;
		mark: string | undefined;
		/** Whether this directory is the one on the page. */
		here: boolean;
		onJoinOn: (dir: DirId) => void;
		onLeave: (dir: DirId) => void | Promise<void>;
		onAbout: (dir: DirId) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const name = directoryName(dir.id, home);
	const phase = saidSession(dir);
	const standing = dirStanding(phase);
	const said = dirCaptionSaid(name, phase);
	const leaving = useAsyncAction(
		async () => await onLeave(dir.id),
		useLateRefusal((why) => leaveRefused(name, why)),
	);
	return (
		<li className={classNames("dirrow", here && "here")} data-dir={mark}>
			<button
				type="button"
				className="room-open"
				aria-label={here ? said : rowOpen(said)}
				aria-current={here ? "page" : undefined}
				onClick={() => onAbout(dir.id)}
			>
				<span className="hash" aria-hidden="true">
					<Icon name="directory" size={14} />
				</span>
				<span className="rname" title={dir.id}>{name}</span>
			</button>
			{standing === ""
				? (
					<Button
						variant="caption"
						className="rwhere"
						aria-label={rowJoinRoomOn(name)}
						disabled={!canInteract}
						onClick={() => onJoinOn(dir.id)}
					>
						<span className="rwhere-said">{railNoRoomsYet}</span>
					</Button>
				)
				: (
					<Button
						variant="caption"
						className="rwhere"
						data-arrival="fade"
						aria-label={said}
						onClick={() => onAbout(dir.id)}
					>
						<span className="rwhere-how">{standing}</span>
					</Button>
				)}
			{canInteract && (
				<RowClose
					title={railLeave}
					said={directoryLeaveLabel(name)}
					closing={leaving}
				/>
			)}
		</li>
	);
}
