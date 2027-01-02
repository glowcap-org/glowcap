// The rail: the rooms this tab is in and the direct conversations it has open,
// as two lists. They are the rail's two lists whatever this tab holds, because
// rooms and direct lines are different kinds of thing rather than different
// places, and a directory is something a row is on rather than a box a row
// lives in. The reader's own seat under the lists is next door in
// `sidebar/Foot.tsx`, because it is about the reader rather than about what
// they hold.
//
// Both "+" fields behave identically (open one and the other closes, click
// away or press Escape and it puts itself away and hands focus back) so they
// are one component held in two places rather than two sets of handlers kept in
// step.
//
// The rooms heading is also the filter, which is how much of the rail the
// reader is looking at. What it asks belongs to the rail rather than to either
// list, because the questions are about rows and both lists hold rows. It hangs
// off that heading because a control with a line of its own over both lists read
// as a third heading with nothing under it. What it never does is move a row: it
// hides and shows, and the order underneath is the reader's.

import { type DirId, dirId } from "../rust/directory_id.ts";
import { Link, useNavigate } from "react-router";
import { homeDirectoryName } from "../../../lib/text/directory.ts";
import { frontPage, yourRooms } from "../../../lib/text/controls.ts";
import { filterCount, railCreateOrOpenIn, railRoomNameNoun } from "../../../lib/text/rail.ts";
import { brandRooms } from "../../../lib/text/page.ts";
import {
	type ComponentProps,
	createContext,
	memo,
	use,
	useDeferredValue,
	useLayoutEffect,
	useMemo,
	useRef,
	useState,
} from "react";
import { useLeavePage } from "../behavior/commitment.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { SurfaceScope } from "../controls/Menu.tsx";
import { useSessionActs } from "../session/acts.ts";
import { implied, named } from "../state/joining/intent.ts";
import {
	destinationName,
	joinMark,
	joinNickTarget,
	joinRefusalTarget,
	joinRoomOffers,
	submittedRoomDestination,
} from "../state/joining/joining.ts";
import { useJoinPlace } from "../rooms/join_form.tsx";
import { policyForRoomPreset } from "../state/rooms/room_policy.ts";
import { type RoomPreset, roomPreset, standingOffered } from "../../../lib/room/policy.ts";
import { CAUGHT_UP, type DmConv, type Invitation, type RoomConv } from "../state/chat/conversation.ts";
import { type DirView, liveRoomNamed, liveRoomNames } from "../state/rooms/directory.ts";
import { DirectMessages } from "./dms.tsx";
import { RefusedJoinRow } from "./RefusedJoinRow.tsx";
import { YourRooms } from "./rooms.tsx";
import { useRailSelectionMotion } from "./selection_motion.ts";
import { ListFilter } from "../controls/ListFilter.tsx";
import { anyAsked, askedNothing, type FilterAnswers, rowShows } from "../controls/list_filter.ts";
import { dirRow, dmRow, inviteRow, railCriteria, type RailRow, roomRow } from "./filter.ts";
import { DirectoryPicks, typeAnotherAddress } from "../rooms/DirectoryPicks.tsx";
import { Wordmark } from "../controls/icons.tsx";
import { SettingsButton } from "../controls/SettingsButton.tsx";
import { MAX_ROOM } from "../../../lib/generated/application_data.ts";
import { Foot } from "./Foot.tsx";
import { RailSection } from "./Section.tsx";
import type { AddField } from "./NamePanel.tsx";
import { useRoomsState, useRoomsStore, useSessionPermission } from "../state/use_state.ts";
import { landsHere } from "../rooms/lands_here.ts";
import { standsIn } from "../state/operations/address.ts";
import { pagePath } from "../browser/base_path.ts";
import { actingDir, emptyDirs, existingRoom } from "../state/all.ts";

type RailItem = RoomConv | DmConv | Invitation | DirView;

interface SidebarProps {
	/** The conversation on the page, or null for none and on Operations. */
	activeKey: string | null;
	railShown: boolean;
}

// Only the field needs each keystroke immediately. The lists can skip
// intermediate searches. Conversation changes and access still apply at once.
const Answers = createContext(askedNothing);

const RailFilter = memo(function RailFilter(props: Omit<ComponentProps<typeof ListFilter>, "answers">) {
	return <ListFilter {...props} answers={use(Answers)} />;
});

export const Sidebar = memo(function Sidebar(props: SidebarProps) {
	const [answers, setAnswers] = useState(askedNothing);
	const filter = useDeferredValue(answers);
	return (
		<Answers value={answers}>
			<SidebarPane {...props} filter={filter} setFilter={setAnswers} />
		</Answers>
	);
});

const SidebarPane = memo(function SidebarPane(
	{ activeKey, railShown, filter, setFilter }: SidebarProps & {
		filter: FilterAnswers;
		setFilter: (answers: FilterAnswers) => void;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	/** Every directory this tab holds, in the order it opened them. */
	const dirs = useRoomsState((state) => state.dirs);
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const mobile = useRoomsState((state) => state.mobile);
	/** Rooms somebody handed this tab and it has not answered yet. */
	const invites = useRoomsState((state) => state.invites);
	const convs = useRoomsState((state) => state.convs);
	const unreads = useRoomsState((state) => state.unreads);
	/** Directories this tab holds with nothing open, which get a row of their
	 * own: holding one is a session and a registered name whatever is open on it. */
	const empty = useMemo(() => emptyDirs({ convs, dirs }), [convs, dirs]);
	// The direct-message section needs to know whether this tab is in any room:
	// a direct line starts from a roster, and any room's roster will do.
	const inARoom = useMemo(() => [...convs.values()].some((conv) => conv.type === "room"), [convs]);
	// Which directory the section's "+" names a room on: the one the page is
	// acting on, which the store answers once for everything that asks. Reaching
	// a room on a directory this tab has not opened is the join card's job, and
	// the card is where the address lives.
	const acting = useRoomsState((state) => actingDir(state)?.id);
	const here = acting ?? dirId("");
	// At most one "+" field is open, which is the rail's rule to keep rather than
	// each section's, so it is one value here instead of a flag in each.
	const app = useAppActs();
	const rooms = useSessionActs();
	const store = useRoomsStore();
	const leavePage = useLeavePage();
	const navigate = useNavigate();
	// Read the destination at the press. Switching rooms or filtering the list
	// leaves the actions of every unchanged row alone.
	const { pickDirect, about, reach, pickRoom } = useMemo(() => {
		/** Move to a conversation, asking first what the page would drop. The one
		 * already on the page drops nothing. */
		const goTo = (key: string, move: () => void | Promise<void>) =>
			standsIn(key, store.get().activeKey) ? move() : leavePage(move);
		const show = (key: string, open: () => Promise<boolean | void>) =>
			void goTo(key, () => void app.showActiveConversation(open()));
		const pickDirect = (key: string) => show(key, () => rooms.showConv(key));
		const about = (dir: DirId) => leavePage(() => app.showDirectory(dir));
		/** Open the join card on what was pressed. The address, not the identity: an
		 * act's address is something to dial, and an identity is what is left after
		 * the routing hints have been taken off it. */
		const reach = (dir: DirId, room?: string) =>
			leavePage(() =>
				app.reachFor({
					source: "press",
					address: named(rooms.dirAddress(dir)),
					...(room != null && { room: named(room) }),
				})
			);
		const pickRoom = (conv: RoomConv) => {
			const { dirs, histories } = store.get();
			// A public room whose directory is not connected, with nothing of
			// it to show, goes to the join form holding its name and directory:
			// retry there, or pick a directory that answers. A room with lines
			// opens, since its history is what the reader came for, and a
			// private room's name alone gets nobody in.
			if (
				!conv.held && conv.membership.state !== "joined" &&
				dirs.get(conv.dir)?.session === "disconnected" &&
				!(histories.get(conv.key)?.some((item) => item.kind === "chat") ??
					false)
			) {
				reach(conv.dir, conv.id);
				return;
			}
			show(conv.key, () => rooms.pickRoom(conv.dir, conv.id, conv.key));
		};
		return { pickDirect, about, reach, pickRoom };
	}, [leavePage, app, rooms, store]);
	const criteria = useMemo(() => railCriteria(dirs, homeDirectory), [dirs, homeDirectory]);
	// Match each row once for both the count and the two lists. The
	// objects come from this render's snapshot, so no second key is needed.
	const matches = useMemo(() => {
		if (!anyAsked(criteria, filter)) return null;
		const visible = new Set<RailItem>();
		let total = invites.length + empty.length;
		const check = (item: RailItem, row: RailRow) => {
			if (rowShows(criteria, filter, row)) visible.add(item);
		};
		for (const invite of invites) check(invite, inviteRow(invite));
		for (const conv of convs.values()) {
			if (conv.type === "directory") continue;
			total++;
			const unread = unreads.get(conv.key) ?? CAUGHT_UP;
			check(conv, conv.type === "room" ? roomRow(conv, unread) : dmRow(conv, unread));
		}
		for (const dir of empty) check(dir, dirRow(dir, homeDirectory));
		return { shows: (item: RailItem) => visible.has(item), count: filterCount(visible.size, total) };
	}, [criteria, filter, invites, convs, unreads, empty, homeDirectory]);
	// With the join card up, this panel is a second view of it: one room name,
	// one lock, and one destination. So where a room lands is the card's address
	// field, resolved exactly as the card resolves it, rather than the directory
	// the reader was last standing on: the panel and the card cannot state two
	// destinations for the one name being typed into both.
	//
	// With a room open there is no card to be a view of, and standing in a room
	// on a directory has one reading: the next room named here goes there. That
	// is the same reading `showRoom` files as an implied address when a room it
	// cannot open puts the card up, so the two surfaces still agree.
	const { destinations, form } = useJoinPlace();
	const join = form?.answers;
	const typed = join?.address.value ?? here;
	const landing = join == null
		? here || null
		: joinNickTarget(typed, join.room.value, destinations, rooms.directoryId)?.directory ?? null;
	const aimed = {
		name: destinationName(
			typed,
			join == null ? here : rooms.directoryId(typed.trim()),
			destinations,
			homeDirectoryName,
		),
		mark: joinMark(form?.resolved.act ?? "join", landing, dirs, destinations),
	};
	// A card behind the phone's list says nothing, so the list speaks for it.
	const onCard = form != null && !(mobile && railShown)
		? joinRefusalTarget(
			submittedRoomDestination(
				form.answers.address.value,
				form.answers.room.value,
				form.answers.room.from,
				form.resolved.fixed,
				form.answers.roomPreset.value,
			),
			destinations,
			rooms.directoryId,
		)
		: null;
	// At most one "+" field is open anywhere in the rail, so this is the open
	// panel's own id rather than a flag per place that could hold one.
	const [open, setOpen] = useState<string | null>(null);
	const hadFocus = useRef(false);
	const opener = (panel: string) => (shown: boolean) =>
		setOpen((current) => shown ? panel : current === panel ? null : current);
	useLayoutEffect(() => {
		if (railShown) return;
		const active = document.activeElement;
		if (active?.closest("#roomsRail") || (hadFocus.current && active === document.body)) {
			document.getElementById("roomsRailToggle")?.focus({ preventScroll: true });
		}
		hadFocus.current = false;
	}, [railShown]);
	useLayoutEffect(() => {
		if (!railShown && open !== null) setOpen(null);
	}, [open, railShown]);

	// What the room field can finish. Rooms come from the directory the field is
	// aimed at, since that is where the room will land and a name advertised
	// somewhere else would open a different room. Direct-line names are the
	// other field's, and they subscribe there so a join does not rebuild this
	// list.
	const roomOffers = open !== "newRoom"
		? undefined
		: join == null
		? liveRoomNames(dirs.get(here)?.liveRooms ?? new Map())
		: joinRoomOffers(join.address.value, join.room.value, dirs, destinations, rooms.directoryId);
	const roomHeld = (name: string) => existingRoom({ convs }, here, name);
	// A room already there is picked by its name, and so is an open one.
	const picksRoom = (name: string, preset: RoomPreset) =>
		preset === "open" || roomHeld(name) != null || liveRoomNamed(dirs.get(here), name) !== undefined;
	// The one field that names a room, whatever this tab holds. Where the room
	// lands is stated on the field rather than decided by where the field sits,
	// so the destination can change without leaving the rail.
	const roomField: AddField = {
		id: "newRoom",
		open: open === "newRoom",
		// Said whatever this tab holds, because the line under the field says it
		// whatever this tab holds; a label that named the destination only
		// sometimes left a listener with less than a reader had.
		label: railCreateOrOpenIn(aimed.name),
		max: MAX_ROOM,
		noun: railRoomNameNoun,
		canAdd: canInteract,
		canChooseAccess: true,
		offers: roomOffers,
		sigil: "#",
		onOpen: opener("newRoom"),
		standingOf: (name) => {
			const held = roomHeld(name);
			if (held != null) return roomPreset(held.policy);
			const live = liveRoomNamed(dirs.get(here), name);
			return live && standingOffered(live.offers);
		},
		onSubmit: (name, preset) => {
			void app.showActiveConversation(
				picksRoom(name, preset)
					? rooms.pickRoom(here, name, roomHeld(name)?.key)
					: rooms.openManagedRoom(here, name, policyForRoomPreset(preset)),
			);
		},
		shown: (name) => {
			const held = roomHeld(name);
			return held != null && standsIn(held.key, activeKey);
		},
		// With the join card on screen, this field and that form name one room:
		// one draft, one lock, and Enter submits the form itself, so the address
		// and name the reader filled in over there are honored rather than
		// silently dropped. The form's id is a pinned selector, and
		// `requestSubmit` is the platform's own way to submit it.
		link: form != null
			? {
				form: "#joinForm",
				watch: "#watchBtn[type=submit]",
				value: form.answers.room.value,
				// The standing the card resolved, not the raw draft: one question
				// cannot have two answers because it is asked in two places.
				roomPreset: form.resolved.standing,
				accessFixed: form.resolved.fixed,
				onValue: (value: string) => app.editJoin({ room: value }),
				onRoomPreset: (roomPreset) => app.editJoin({ roomPreset }),
			}
			: undefined,
		// With the card up the destination is one of this tab's own directories
		// away, so it is changed here rather than by sending the reader to the
		// card to change it: picking writes the card's address exactly as typing
		// in this field writes the card's room name, and the panel's line, the
		// card's field and the card's stripe all move together because all three
		// read that one answer. An address this tab does not hold has nowhere
		// here to be typed, so that last row hands over the field where it can be.
		//
		// A pick is an edit and files no act, so it leaves every other answer
		// standing. An act would supersede the one the reader is
		// answering and take the room name in this very field with it.
		picks: join != null
			? (close: () => void) => (
				<DirectoryPicks
					className="where-picks"
					address={join.address.value}
					dirs={dirs}
					context={destinations}
					onPick={(address) => {
						app.editJoin({ address });
						close();
					}}
					onElsewhere={() =>
						typeAnotherAddress(() => {
							close();
							// The card is already the surface here, so nothing is
							// filed. On a phone it is still a screen away, which is
							// what this brings forward; on a wide window it is
							// already beside this panel, which stays where it is.
							app.showJoinCard();
						})}
				/>
			)
			: undefined,
		// Without a card there is nothing to be a second view of, so this press is
		// what puts one there, and that is an act: it carries the room being named
		// and the directory this panel was aimed at, so nothing has to be picked
		// again. It ends where the menu's last row ends, because a reader who
		// pressed "change directory" is going to type one, and arriving in front
		// of a card with the caret nowhere asks them to find the field the press
		// was about.
		onElsewhere: join != null
			? undefined
			: (name: string) =>
				leavePage(() =>
					typeAnotherAddress(() =>
						app.reachFor({
							source: "press",
							room: named(name),
							address: implied(rooms.dirAddress(here)),
						})
					)
				),
		// Stated whether or not this tab holds more than one directory. A room row
		// stays quiet about its directory while there is only one, because there
		// is nothing to tell apart; this panel is the one moment the answer is
		// still open, so it says where the room is going even then.
		where: aimed,
	};

	const roomHeading = useRef<HTMLDivElement>(null);
	const railBody = useRef<HTMLDivElement>(null);
	useRailSelectionMotion(railBody, activeKey);

	return (
		<SurfaceScope hidden={!railShown} returnTo="roomsRailToggle">
			<nav
				id="roomsRail"
				className="sidebar"
				aria-label={brandRooms}
				inert={!railShown}
				onFocusCapture={() => hadFocus.current = true}
				onBlurCapture={(event) => {
					const next = event.relatedTarget;
					if (next !== null && !event.currentTarget.contains(next)) hadFocus.current = false;
				}}
			>
				<div className="workspace">
					<span className="rail-toggle-space" aria-hidden="true" />
					<Link
						className="wordmark-link"
						to="/"
						aria-label={frontPage}
						onClick={(press) => {
							if (!landsHere(press)) return;
							press.preventDefault();
							// The address moves first. Closing the room first would write the
							// front over the room's own entry, and Back would skip it.
							leavePage(() => {
								void navigate("/", { replace: pagePath() === "/" });
								app.showJoinCard();
							});
						}}
					>
						<Wordmark />
					</Link>
					<SettingsButton
						id={railShown ? "settingsBtn" : undefined}
						mobile={mobile}
					/>
				</div>
				<div className="sidebar-body" ref={railBody}>
					<RailSection
						title={yourRooms}
						listId="roomList"
						field={roomField}
						head={roomHeading}
						heading={
							<RailFilter
								id="railFilter"
								title={yourRooms}
								anchor={roomHeading}
								criteria={criteria}
								count={matches?.count}
								onAnswers={setFilter}
							/>
						}
					>
						<YourRooms
							convs={convs}
							unreads={unreads}
							dirs={dirs}
							home={homeDirectory}
							activeKey={activeKey}
							empty={empty}
							invites={invites}
							shows={matches?.shows}
							onTake={rooms.acceptInvite}
							onDrop={rooms.declineInvite}
							onPick={pickRoom}
							onAbout={about}
							onJoinOn={reach}
						/>
						<RefusedJoinRow onCard={onCard} />
					</RailSection>
					<DirectMessages
						roomPanel={roomField}
						convs={convs}
						unreads={unreads}
						activeKey={activeKey}
						inARoom={inARoom}
						dirs={dirs}
						home={homeDirectory}
						shows={matches?.shows}
						open={open === "newDm"}
						onOpen={opener("newDm")}
						onSubmit={(name) => {
							void app.showActiveConversation(rooms.startDm(name));
						}}
						onSelect={pickDirect}
						onAbout={about}
					/>
				</div>
				<Foot dirs={dirs} home={homeDirectory} />
			</nav>
		</SurfaceScope>
	);
});
