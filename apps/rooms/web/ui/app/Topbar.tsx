// The header over the conversation: where you are, what kind of line it is, and
// the controls that act on it. Standing on /ops it keeps its shell duties,
// the rail toggle and Settings, and wears the operations title and the way
// between panes instead of a conversation's.
//
// Every word and every pressed-state here is derived from the conversation on
// screen. A header that several functions each set part of ends up with one of
// them rewriting a label another left describing a wait that was over.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import { memo, useLayoutEffect, useRef } from "react";
import { GoesWithPage } from "../behavior/commitment.tsx";
import { RollingCount } from "../controls/RollingCount.tsx";
import { still, TRAVEL } from "../behavior/motion.ts";
import {
	factLineClosed,
	factLineNotOpen,
	markPrivateRoom,
	memberOffline,
	membersTitle,
	titleAboutDirectory,
	titleAboutDm,
	titleAboutRoom,
	titleCloseDm,
	titleDmEncrypted,
	titleDmEncryptedLong,
	titleLeaveDirectory,
	titleLeavePrivateRoom,
	titleLeaveRoom,
	titleMembersHere,
	titleNoRoomYet,
} from "../../../lib/text/conversation.ts";
import { awayOf, awayWords, type Conv, type DmConv, peopleHere, type SessionConv } from "../state/chat/conversation.ts";
import { DirectAvatar } from "../controls/Avatar.tsx";
import { Icon } from "../controls/icons.tsx";
import { type Leaving, useLeaveConversation, useLeaveDirectory } from "../rooms/leaving.ts";
import { roomMarkGlyph } from "../rooms/room_mark.tsx";
import { roomPreset } from "../../../lib/room/policy.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { panesHeld } from "../state/operations/panes.ts";
import { loadOpsPage } from "../operations/loads.ts";
import { useArrived } from "../behavior/lazy.ts";
import { SettingsButton } from "../controls/SettingsButton.tsx";
import { StandingMenu } from "../rooms/Standing.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { useLayerOpen } from "../behavior/use_layer.ts";
import { useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { standingFor } from "../state/all.ts";
import { useWriting } from "../chat/writing.tsx";
import { NO_MEMBERS } from "../state/store.ts";
import { peerHere } from "../state/chat/writing.ts";
import { roomCalled } from "../content/text.ts";
import { operationsTitle } from "../../../lib/text/settings.ts";

/** What the title says, and what its mark would do. */
function titleOf(conv: Conv | null, home: DirId | null): { name: string; said: string } {
	if (!conv) return { name: titleNoRoomYet, said: titleNoRoomYet };
	if (conv.type === "directory") {
		const name = directoryName(conv.dir, home);
		return { name, said: titleLeaveDirectory(name) };
	}
	if (conv.type === "room") {
		// A held room's leave is one-way. There is no name to walk back in by,
		// and the control is where that has to be said, before it is pressed.
		return {
			name: conv.id,
			said: conv.held ? titleLeavePrivateRoom(conv.id) : titleLeaveRoom(conv.id),
		};
	}
	return { name: conv.id, said: titleCloseDm(conv.id) };
}

/** What a direct line's chip says about how the message will travel.
 *
 * A direct line has no roster, so this chip is the whole story, which is why the
 * header carries no second copy of it. The browser offers only WebRTC and
 * Noise-relay direct lines, so a live one is always encrypted peer to session. A
 * phone has no room for the full phrase. */
function provenanceOf(conv: DmConv, online: boolean, narrow: boolean): string {
	if (conv.line.state === "closed") return factLineClosed;
	if (!online) return memberOffline;
	// Not "Introducing…", which claims something is happening, and after an
	// opening has failed nothing is. This says the state a reader can act on,
	// and it stays true while the line is being opened.
	if (conv.line.state !== "live") return factLineNotOpen;
	return narrow ? titleDmEncrypted : titleDmEncryptedLong;
}

/** The way between Operations panes, which arrives with the Operations page.
 * Until then its place is held, so the bar does not move when it lands. */
function OpsPlace({ held }: { held: boolean }) {
	const page = useArrived(loadOpsPage);
	if (page == null) return held && <span className="ops-nav" />;
	return <page.OpsPlace />;
}

/** Leaving a named room is calm and reversible, so the mark wears the quiet
 * ink. Danger is kept for the one leave that cannot be walked back: a private
 * room, which the label already warns about in the same condition. */
function LeaveMark({ said, oneWay, leaving }: { said: string; oneWay?: boolean; leaving: Leaving }) {
	return (
		<IconButton
			id="leaveBtn"
			className="leave-x"
			icon="close"
			label={said}
			size="small"
			variant="ghost"
			tone={oneWay ? "danger" : "neutral"}
			busy={leaving.busy}
			onClick={(event) => void leaving.run(event.currentTarget)}
		/>
	);
}

function LeaveConversation({ conv, said }: { conv: SessionConv; said: string }) {
	return (
		<LeaveMark said={said} oneWay={conv.type === "room" && conv.held} leaving={useLeaveConversation(conv, false)} />
	);
}

function LeaveDirectory({ dir, name, said }: { dir: DirId; name: string; said: string }) {
	return <LeaveMark said={said} leaving={useLeaveDirectory(dir, name, false)} />;
}

function TopbarPane(
	{
		conv,
		ops,
		railShown,
		rosterShown,
		onToggleRoster,
	}: {
		conv: Conv | null;
		/** Standing on /ops: the bar keeps its shell controls and wears the
		 * operations title, with the panes beside it. */
		ops: boolean;
		railShown: boolean;
		rosterShown: boolean;
		onToggleRoster: () => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const openModalFrom = useOpenModal();
	const app = useAppActs();
	const acts = useSessionActs();
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const mobile = useRoomsState((state) => state.mobile);
	const online = useRoomsState((state) => conv?.type === "dm" && peerHere(state, conv));
	const standing = useRoomsState((state) => conv?.type === "room" ? standingFor(state, conv) : "");
	const opsHeld = useRoomsState((state) => state.opsHeld);
	const roster = useRoomsState((state) =>
		conv?.type === "room" ? state.members.get(conv.key) ?? NO_MEMBERS : NO_MEMBERS
	);
	const memberCount = conv?.type === "room" ? peopleHere(conv, roster) : 0;
	// A room that has not said who is in it has no count yet.
	const counted = roster.size > 0 || memberCount > 0;
	const away = useRoomsState((state) =>
		conv?.type === "dm" ? awayOf(awayWords(state.convs, state.members), conv.dir, conv.id) : null
	);
	const railSpace = <span className="rail-toggle-space" aria-hidden="true" />;
	const settings = (
		<span className="topbar-settings" data-revealed={!railShown || undefined} inert={railShown}>
			<span className="soft-reveal" data-revealed={!railShown || undefined}>
				<SettingsButton
					id={railShown ? undefined : "settingsBtn"}
					mobile={mobile}
				/>
			</span>
		</span>
	);
	const { place } = useWriting();
	const aboutOpen = useLayerOpen(conv?.type === "directory" ? "directory" : "conversation");
	if (ops) {
		return (
			<header className="topbar ops-bar">
				{
					/* The plain word, in the conversation title's own chip: a
				    conversation title carries no product logo, and the rail
				    toggle beside this already wears the mark. */
				}
				<h1 id="roomTitle">
					{railSpace}
					<span className="title-chip">
						<span id="operationsTitle" data-arrival="fade">{operationsTitle}</span>
					</span>
				</h1>
				<OpsPlace held={panesHeld(opsHeld).length > 1} />
				<span className="spacer" />
				{settings}
			</header>
		);
	}
	const title = titleOf(conv, homeDirectory);
	const isRoom = conv?.type === "room";
	const isDirectory = conv?.type === "directory";
	// How many people are here now, rather than how many the room has ever seen:
	// the roster behind this button draws the same distinction in words.
	const said = titleMembersHere(memberCount);
	// The title names the thing you are in. A room is a place, so it wears its
	// hash, or a lock, if it is private, which is the one place a reader can
	// see without leaving that this room is not one anybody can walk into by
	// name. A directory wears the same glyph the rail already uses for one. A
	// direct line is a person, so it wears the same chip the rail and the log
	// already use. What kind of path the messages take is the provenance beside
	// the title, not a second mark fighting the face.
	const heldRoom = conv?.type === "room" && conv.held;
	const roomStanding = conv?.type === "room" ? roomPreset(conv.policy) : null;
	const sigil = roomStanding !== null
		? roomMarkGlyph(roomStanding, 15)
		: isDirectory
		? <Icon name="directory" size={15} />
		: conv?.type === "dm"
		? <DirectAvatar conv={conv} online={online} away={away} />
		: null;
	const aboutControls = isDirectory ? "dircardTitle" : "convcardTitle";
	const about = conv === null
		? undefined
		: conv.type === "directory"
		? titleAboutDirectory(directoryName(conv.dir, homeDirectory))
		: conv.type === "room"
		? titleAboutRoom(roomCalled(conv.id, conv.held))
		: titleAboutDm(conv.id);
	const openAbout = (event: { currentTarget: HTMLElement }) =>
		openModalFrom(event.currentTarget, () => {
			if (conv?.type === "directory") app.aboutDirectory(conv.dir);
			else app.aboutConversation();
		});
	return (
		<header className="topbar">
			<h1 id="roomTitle">
				{railSpace}
				<span className="title-chip">
					{conv === null
						? (
							<>
								<span id="roomSigil" hidden />
								<span id="roomName">{title.name}</span>
							</>
						)
						: (
							<button
								type="button"
								id="roomAbout"
								className="title-about"
								data-arrival="fade"
								aria-haspopup="dialog"
								aria-expanded={aboutOpen}
								aria-controls={aboutOpen ? aboutControls : undefined}
								aria-label={about}
								title={about}
								onClick={openAbout}
							>
								<span
									className={heldRoom ? "hash held-lock" : isRoom || isDirectory ? "hash" : undefined}
									id="roomSigil"
									title={heldRoom ? markPrivateRoom : undefined}
								>
									{sigil}
								</span>
								<span id="roomName">{title.name}</span>
							</button>
						)}
					{conv !== null && canInteract && (conv.type === "directory"
						? <LeaveDirectory key={conv.key} dir={conv.dir} name={title.name} said={title.said} />
						: <LeaveConversation key={conv.key} conv={conv} said={title.said} />)}
				</span>
			</h1>
			<span
				className={conv?.type === "dm"
					? (online && conv.line.state !== "closed" ? "provenance show" : "provenance show offline")
					: "provenance"}
				id="provenance"
				role="note"
			>
				<span className="lock" id="provenanceLock">
					<Icon name="lock" size={12} />
				</span>
				<span id="provenanceText">
					{conv?.type === "dm" ? provenanceOf(conv, online, mobile) : ""}
				</span>
			</span>
			<span className="spacer" />
			{
				/* Settings travels with the list: in the rail while it is up, and
				    on this bar when it is away. It sits to the left of standing,
				    not beside members. That end of the bar is already the roster. */
			}
			{settings}
			{
				/* Where the reader stands in this one room. The innermost of the three
			    levels, and the only one that belongs to a conversation rather than
			    to the reader, which is why it is the only one drawn in a header.
			    Not on a phone, where the header holds a back mark, a name, and two
			    controls already. The other two levels are reachable there, from the
			    foot of the rail and from a directory's card. It is said on the
			    room's roster, so it stands while the reader is on it and can speak
			    there, and through a short drop. */
			}
			{isRoom && (
				<GoesWithPage value>
					<StandingMenu
						// Each room's own, so a refusal or a reason typed for one is
						// never said for the next.
						key={conv.key}
						id="roomStanding"
						own={conv.standing}
						effective={standing}
						follows={directoryName(conv.dir, homeDirectory)}
						about={roomCalled(conv.id, conv.held)}
						onSay={(said) => acts.setRoomStanding(conv.key, said)}
						pending={conv.standingPending}
						disabled={!canInteract}
						undrawn={mobile || (place !== "posts" && place !== "unlinked")}
					/>
				</GoesWithPage>
			)}
			{
				/* Wherever the member column stands, this shows and hides it. Before
				    a room is open the wide layout still draws the column, saying
				    what would fill it, so the button is there too and counts
				    nothing: a zero would report a room with nobody in it. A room
				    that has not said who is in it counts nothing for the same
				    reason. A phone draws no column there, so it has nothing to put
				    away. */
			}
			<MembersControl
				label={isRoom && counted ? said : membersTitle}
				mobile={mobile}
				count={memberCount}
				room={isRoom && counted ? conv.key : null}
				pressed={rosterShown}
				hidden={!isRoom && (conv !== null || mobile)}
				onClick={onToggleRoster}
			/>
		</header>
	);
}

function MembersControl({ label, mobile, count, room, pressed, hidden, onClick }: {
	label: string;
	mobile: boolean;
	count: number;
	room: string | null;
	pressed: boolean;
	hidden: boolean;
	onClick(): void;
}) {
	const control = useRef<HTMLButtonElement>(null);
	const width = useRef(0);
	const resizing = useRef<Animation | undefined>(undefined);
	// Past two digits the exact number stops being what anyone reads: a
	// room of 143 and a room of 178 are the same room to a reader. The
	// roster behind the button keeps the real figure, as does the label
	// the button answers to.
	const badge = room === null ? "" : count > 99 ? "99+" : String(count);
	useLayoutEffect(() => {
		const button = control.current;
		if (button == null) return;
		const from = resizing.current?.playState === "running" ? button.offsetWidth : width.current;
		resizing.current?.cancel();
		resizing.current = undefined;
		const to = button.offsetWidth;
		width.current = to;
		if (!from || !to || Math.abs(from - to) < 1 || still()) return;
		resizing.current = button.animate([{ width: `${from}px` }, { width: `${to}px` }], TRAVEL);
	}, [badge, hidden, mobile]);
	return (
		<IconButton
			id="membersToggle"
			ref={control}
			icon="group"
			label={label}
			size={mobile ? "large" : "normal"}
			badge={room === null ? undefined : <RollingCount count={count} said={badge} of={room} />}
			aria-pressed={pressed}
			hidden={hidden}
			onClick={onClick}
		/>
	);
}

// Memoised: see `useRoomsState`. None of these props change with a keystroke.
export const Topbar = memo(TopbarPane);
