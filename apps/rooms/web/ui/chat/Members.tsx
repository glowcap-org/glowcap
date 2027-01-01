// Who is in the room. On a wide screen this is the right-hand column. On a phone
// it is a sheet that slides up over the conversation. Both are this component.
//
// The header's count button counts the same people, through `peopleHere`, so
// the number on the button and the list behind it cannot disagree.

import { useLeavePage } from "../behavior/commitment.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { memo, useLayoutEffect, useMemo, useRef } from "react";
import {
	arrivals,
	type BridgeFacts,
	membersHere,
	type RoomConv,
	type RosterShown,
	watchingHere,
} from "../state/chat/conversation.ts";
import type { RoomMemberState } from "../../../lib/room/presence.ts";
import { saidSession } from "../state/rooms/directory.ts";
import { useConversationMembers, useRoomsState, useSessionPaused, useSessionPermission } from "../state/use_state.ts";
import { arrive, fillIn } from "../behavior/motion.ts";
import { useTextArrival } from "../behavior/text_arrival.ts";
import { openingDirect } from "../../../lib/text/session_notices.ts";
import { memberDetail, memberIdentity } from "../state/rooms/member_identity.ts";
import { nothingWhilePaused } from "../../../lib/text/directory.ts";
import { useOpenModal } from "../behavior/modal.ts";
import type { State } from "../state/store.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { LoadingRows } from "../controls/Loading.tsx";
import { PresenceAvatar } from "../controls/Avatar.tsx";
import {
	memberAbout,
	memberProfileLabels,
	membersTitle,
	memberYouSuffix,
	presenceAway,
	presenceOffline,
	presenceOnline,
	rosterDirectoryAway,
	rosterHere,
	rosterJoinARoom,
	rosterManageIdentity,
	rosterMessageDirectly,
	rosterNotIn,
	rosterWaiting,
} from "../../../lib/text/conversation.ts";

interface Roster {
	/** Members: the reader first, then online, then alphabetical. */
	rows: [string, RoomMemberState][];
	online: number;
}

/** The page locale's ordering, built once. It is the comparison `localeCompare` makes with no
 * arguments. */
const collator = new Intl.Collator();

/** The word that says what kind of member a row is, beside what else is known
 * of them: the kind the member declares in this room. Every Rooms bot declares
 * itself a bot as it joins. A person, or a member who declares nothing, has
 * none. */
function memberKind(profile: RoomMemberState["profile"]): string {
	return profile?.kind && profile.kind !== "person" ? memberProfileLabels[profile.kind] : "";
}

/** The roster in the order it is read, with `you` the name this directory
 * granted this reader.
 *
 * A reader looking for themselves knows exactly one name in the list and has to
 * find it among the rest, which is a scan every time and a longer one the busier
 * the room. First is the one position that never moves. Nothing else about the
 * row changes: the list already says which one is yours, and a second mark
 * saying it again would be answering a question the position has answered. */
export function rosterOf(members: ReadonlyMap<string, RoomMemberState>, you: string): Roster {
	const mine = (name: string) => Number(name === you);
	const rows = [...members].sort((a, b) =>
		mine(b[0]) - mine(a[0]) ||
		Number(b[1].online) - Number(a[1].online) ||
		collator.compare(a[0], b[0])
	);
	return { rows, online: membersHere(members) };
}

function MemberRowView(
	{ conv, bridge, name, standing, you, reachable }: {
		/** The room this roster belongs to, which the member card needs to say
		 * where its reading came from. */
		conv: string;
		/** What the bridge behind this room calls its own, or undefined in an
		 * ordinary room. */
		bridge: BridgeFacts | undefined;
		name: string;
		standing: RoomMemberState;
		you: boolean;
		reachable: boolean;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	// Presence is worn by the member's own chip: the pip over its corner is a
	// filled dot when online and a hollow ring when offline, and it names the
	// state for a screen reader. The button beside it, when there is one,
	// offers a direct line to any member the directory says is reachable,
	// other than yourself. Its glyph is two endpoints with nothing in between:
	// that is the act of opening a line.
	const app = useAppActs();
	const acts = useSessionActs();
	const openModalFrom = useOpenModal();
	const leavePage = useLeavePage();
	// The line being opened to this member spins on the button that asked for
	// it. A boolean selector repaints only the row whose answer changes.
	const opening = useRoomsState((state) => {
		const target = state.opening.get(null)?.target;
		return target?.kind === "direct" && target.peer === name && target.directory === state.convs.get(conv)?.dir;
	});
	// Away is a third thing to be, and it is about somebody who is here rather
	// than a way of being absent: the pip says away, and the reason goes beside
	// the name where it answers the question the pip raises.
	const online = standing.online;
	const away = online && standing.away !== "";
	const said = away ? presenceAway : online ? presenceOnline : presenceOffline;
	const identity = memberIdentity(name, standing, bridge);
	const profile = standing.profile;
	const kind = memberKind(profile);
	const detail = [kind, memberDetail(identity, standing) || profile?.about].filter(Boolean).join(" · ");
	return (
		<li className={said} data-network={identity.network}>
			{
				/* The lockup is the press: pointing at a person opens what is known
				    about them, the same act the other rail's rows carry, so two lists
				    a reader sees side by side behave alike. The chip and the two lines
				    of text go inside it together, because a name and the face beside
				    it are one thing to aim at. The direct-line mark stays outside as
				    its own act, so opening a card and opening a line never share a
				    target. */
			}
			<button
				type="button"
				className="member-face"
				title={memberAbout(identity.name)}
				onClick={(event) => openModalFrom(event.currentTarget, () => app.aboutMember({ conv, name }))}
			>
				<PresenceAvatar name={identity.name} state={said} reason={away ? standing.away : undefined} />
				{
					/* The name truncates, so it carries itself. A long name would
				    simply have been unreadable spelled out under the row. */
				}
				<span className="name-line">
					{
						/* The mark sits beside the name rather than inside it. Inside,
						    it shared the name's box, so a name long enough to need an
						    ellipsis took the mark away with it, and a bridged member
						    is exactly who carries a long name, so the mark went missing
						    where it was most worth having. Out here the name is the
						    only part that gives way. */
					}
					<span className="name-row">
						<span className="name" title={identity.name}>
							{identity.name}
							{you && memberYouSuffix}
						</span>
						{identity.mark !== null && (
							<span className="chip bridge-chip" data-network={identity.network}>{identity.mark}</span>
						)}
					</span>
					{
						/* The row's second line: an away reason, a network, or being
				    gone. It is empty for a plain member who is here, because the
				    pip has already said that. The row holds this line's height
				    either way (members.css), because a roster is a live list, and
				    rows that grew when somebody stepped away would move every
				    other row under the reader's pointer to say it. */
					}
					<span className={away ? "away-said" : "member-said"} title={away ? standing.away : undefined}>
						{detail}
					</span>
				</span>
			</button>
			{canInteract && you && standing.seat !== undefined
				? (
					<IconButton
						className="dm-btn"
						icon="gear"
						label={rosterManageIdentity(bridge?.badge ?? "bridge")}
						size="small"
						tone="teal"
						onClick={(event) => {
							event.stopPropagation();
							app.aboutConversation("bridge");
						}}
					/>
				)
				: canInteract && !you && reachable && (
					<IconButton
						className="dm-btn"
						icon="direct"
						label={opening ? openingDirect(identity.name) : rosterMessageDirectly(identity.name)}
						size="small"
						tone="teal"
						busy={opening}
						onClick={(e) => {
							e.stopPropagation();
							leavePage(() => void acts.startDm(name));
						}}
					/>
				)}
		</li>
	);
}

function MembersPane(
	{ conv, shown }: {
		conv: RoomConv | null;
		shown: boolean;
	},
) {
	// Each fact of the directory by itself, so a room listed there or a line
	// counted elsewhere does not redraw the roster.
	const directory = (state: Readonly<State>) => conv == null ? undefined : state.dirs.get(conv.dir);
	const nick = useRoomsState((state) => directory(state)?.saidNick ?? "");
	const away = useRoomsState((state) => conv != null && saidSession(directory(state)) === "disconnected");
	const dmable = useRoomsState((state) => directory(state)?.dmablePeers);
	const members = useConversationMembers(conv?.key ?? null);
	const roster = useMemo(() => rosterOf(members, nick), [members, nick]);
	const list = useRef<HTMLUListElement>(null);
	const previous = useRef<RosterShown>({ key: null, names: new Set() });
	useLayoutEffect(() => {
		const key = conv?.key ?? null;
		const names = roster.rows.map(([name]) => name);
		const rise = arrivals(previous.current, key, names);
		// The first of a room's members come all at once, in place of the wait for them.
		const first = previous.current.key === key && previous.current.names.size === 0 && names.length > 0;
		previous.current = { key, names: new Set(names) };
		const rows = list.current;
		if (!shown || rows == null) return;
		if (first) fillIn(rows, .65);
		for (const at of rise) {
			const row = rows.children[at];
			if (row != null) arrive(row);
		}
	}, [conv?.key, roster, shown]);
	const paused = useSessionPaused();
	// Before the first join there is no room to have a roster, so the pane says
	// what would fill it rather than reporting a wait that is not happening. A
	// room with nobody listed yet has its list on the way, in the list's place,
	// unless the reader is out of it, when no list is coming.
	const watching = conv == null ? 0 : watchingHere(conv);
	const summary = !conv
		// A paused link is answered with no session, so it has no room and never
		// will while it is paused: telling this reader to join one names an act
		// that is closed to them, and the invitation reads as an explanation.
		? paused ? nothingWhilePaused : rosterJoinARoom
		: roster.rows.length + watching === 0
		? conv.membership.state === "unavailable" ? rosterNotIn : away ? rosterDirectoryAway : null
		: rosterHere(roster.online + watching, roster.rows.length + watching, watching);
	const copy = useTextArrival<HTMLParagraphElement>(summary);
	return (
		<aside className="members" id="memberPane" aria-label={membersTitle}>
			<div className="members-body">
				<h2 className="overline">{membersTitle}</h2>
				{summary == null
					? <LoadingRows said={rosterWaiting} />
					: (
						<p id="presenceSummary" className={!conv && !paused ? "guidance" : undefined} ref={copy}>
							{summary}
						</p>
					)}
				<ul id="members" ref={list}>
					{conv &&
						roster.rows.map(([name, standing]) => (
							<MemberRow
								key={name}
								conv={conv.key}
								bridge={conv.bridge}
								name={name}
								standing={standing}
								you={name === nick}
								reachable={dmable?.has(name.toLowerCase()) === true}
							/>
						))}
				</ul>
			</div>
		</aside>
	);
}

// A row is redrawn only when its props change. Most presence events replace one member's standing
// and leave the rest, so one row redraws. A roster event rebuilds every standing, so every row does.
const MemberRow = memo(MemberRowView);

// Memoised: see `useRoomsState`. None of these props change with a keystroke.
export const Members = memo(MembersPane);
