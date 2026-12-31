// What stands in the composer's send slot while the conversation cannot take a
// line. Its room is not joined, and the slot holds the join or its retry. Or
// the reader only watches the room, and the slot holds the join. Or they joined
// a bridged room without being on its network, and it holds the link. Each is
// put where a reader who meant to write is looking. Or a direct line has ended,
// and it holds the reconnect (`direct_attempt.ts`).
//
// A join the reader did not start stands there only once its progress shows,
// so a join that ends at once does not flash a press. One they pressed here
// stays where they pressed it until the join has run, and when it ends with
// the room joined, the keyboard moves on to the field the send slot serves,
// as a typing field's does when it goes (`TerminalOpened.tsx`).
import { type ReactNode, type RefObject, useContext, useEffect, useLayoutEffect, useRef, useState } from "react";
import { useFocusHandOn } from "../focus_hand_on.ts";
import { actionRefusal, SurfaceShown } from "../async_action.ts";
import { composerJoinRefused, composerLink } from "../../../lib/text/controls.ts";
import { directReconnect, directReconnecting } from "../../../lib/text/direct_reconnect.ts";
import { roomBridgeName } from "../../../lib/text/room_authority.ts";
import { useJoinWait } from "../ActionFeedback.tsx";
import { Button } from "../Button.tsx";
import { type Conv, roomIssue, watcherRefused } from "../conversation.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomPlace, useRoomsState, useSessionPermission } from "../hooks.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { roomWay } from "../store/rooms.ts";
import { ROOM_PRESS } from "../text.ts";
import { useDirectAttempt } from "./direct_attempt.ts";

/** A join this composer's press asked for, keyed on its room, with why the room
 * was not joined when it was pressed, and whether the join has been seen under
 * way. Asking settles once the request is taken, before the room is joined, so
 * the join itself is what ends it. */
export interface StartedJoin {
	readonly room: string;
	readonly issue: string;
	readonly seen: boolean;
}

/** `started` as the composer now shows `room`, whose join is under way when
 * `joiningNow`: held until the join has been seen to run and end, and dropped
 * once the room is `joined` or for another room. A join can end between two
 * reports, so a new `issue` ends it too. */
export function followStartedJoin(
	started: StartedJoin | null,
	room: string | null,
	joiningNow: boolean,
	joined: boolean,
	issue: string,
): StartedJoin | null {
	if (started == null) return null;
	if (started.room !== room || joined) return null;
	if (joiningNow) return started.seen ? started : { ...started, seen: true };
	if (started.seen || (issue !== "" && issue !== started.issue)) return null;
	// The last refusal is gone, so the same one again is this join's.
	return issue === started.issue ? started : { ...started, issue };
}

/** Whether the press stands while a join may be under way: at once for one
 * this composer started, and for any other once its progress shows. */
export function joinPressShown(joiningNow: boolean, progressShown: boolean, startedHere: boolean): boolean {
	return !joiningNow || progressShown || startedHere;
}

/** The press that stands in the send's place, or null for the send. `field`
 * is the composer's field, which the keyboard moves to once a join pressed
 * here has joined the room. `why` is the refusal a press here met, or what keeps
 * a direct line from being pressed, which the composer says until that changes. A reader who has
 * gone to another conversation by then, or put a list over this one, hears it
 * as a notice naming the room.
 * `wait` counts down a wait that holds the join, which bars the press.
 * `closed` says there is nothing to write here: the reader may only read, the
 * directory is not connected, or the conversation is at a stop until they press,
 * or runs the join they pressed here. One on its way back by itself is not
 * closed. */
export function useComposerReconnect(
	conv: Conv | null,
	field: RefObject<HTMLElement | null>,
): { press: ReactNode; why: string; wait: ReactNode; closed: boolean } {
	const canInteract = useSessionPermission("interactWorkspace");
	const browser = useRoomsBrowser();
	const session = useRoomsSession();
	const [recovering, setRecovering] = useState<ReadonlySet<string>>(() => new Set());
	const [started, setStarted] = useState<StartedJoin | null>(null);
	const [refusal, setRefusal] = useState<{ room: string; why: string } | null>(null);
	const direct = useDirectAttempt(conv);
	const room = conv?.type === "room" ? conv : null;
	const place = useRoomPlace(conv);
	const directoryAway = useRoomsState((state) =>
		conv != null && state.dirs.get(conv.dir)?.session === "disconnected"
	);
	const wait = useJoinWait(room?.dir ?? "", room?.id ?? "");
	// A watcher joins from here, choosing a name first if they have none.
	const way = place == null ? null : place === "watching" ? "join" : roomWay(place);
	const joiningNow = way === "joining";
	const joiningProgress = useProgress(joiningNow, PRESENTATION.connection, conv?.key);
	const startedHere = started != null && started.room === room?.key;
	const joined = room != null && way == null;
	// A watcher's join can be refused while they go on watching.
	const refused = room == null ? "" : watcherRefused(room);
	const issue = room == null ? "" : refused || roomIssue(room);
	const shown = useRef<string | null>(null);
	const surface = useRef(true);
	surface.current = useContext(SurfaceShown);
	useLayoutEffect(() => {
		shown.current = room?.key ?? null;
		return () => {
			shown.current = null;
		};
	}, [room?.key]);
	// A join under way answers the refusal before it, whoever started it.
	useEffect(() => {
		if (joiningNow) setRefusal(null);
	}, [joiningNow, room?.key]);
	useLayoutEffect(() => {
		const next = followStartedJoin(started, room?.key ?? null, joiningNow, joined, issue);
		if (next !== started) setStarted(next);
		if (joined || (refusal != null && refusal.room !== room?.key)) setRefusal(null);
	}, [started, refusal, room?.key, joiningNow, joined, issue]);
	if (direct.ended) {
		const press = !direct.offered ? null : (
			<ComposerPress
				id="dmReconnect"
				busy={direct.busy}
				busyLabel={directReconnecting}
				field={field}
				onPress={direct.reconnect}
			>
				{directReconnect}
			</ComposerPress>
		);
		return { press, why: direct.why, wait: null, closed: true };
	}
	// A read-only session writes nowhere.
	if (conv != null && !canInteract) return { press: null, why: "", wait: null, closed: true };
	if (room != null && place === "unlinked") {
		const press = (
			<ComposerPress
				id="roomReconnect"
				busy={false}
				field={field}
				onPress={() => browser.aboutConversation("bridge")}
			>
				{composerLink(roomBridgeName(room.bridge))}
			</ComposerPress>
		);
		return { press, why: "", wait: null, closed: true };
	}
	// A moderator can let this reader post, and nothing here asks for it.
	if (place === "reads") return { press: null, why: "", wait: null, closed: true };
	if (
		room == null || way == null ||
		!joinPressShown(joiningNow, joiningProgress, startedHere)
	) {
		return { press: null, why: "", wait: null, closed: directoryAway };
	}
	// Waiting on a directory that is not connected: there is nothing to press.
	const waitsOnDirectory = way === "away";
	// A new link is taken on the room card.
	const restore = way === "access";
	const recover = () => {
		if (recovering.has(room.key)) return;
		if (restore) {
			browser.aboutConversation("capabilities");
			return;
		}
		if (wait.holds()) return;
		setRecovering((was) => new Set(was).add(room.key));
		setRefusal(null);
		setStarted({ room: room.key, issue, seen: false });
		void actionRefusal(() => session.recoverRoom(room.key)).then((refused) => {
			setRecovering((was) => new Set([...was].filter((key) => key !== room.key)));
			if (refused === "") return;
			setStarted((was) => was?.room === room.key ? null : was);
			const here = shown.current === room.key;
			if (here) setRefusal({ room: room.key, why: refused });
			if (!here || !surface.current) browser.toast("failure", composerJoinRefused(room.id, refused));
		});
	};
	const pressedHere = recovering.has(room.key) || startedHere;
	const press = (
		<ComposerPress
			id="roomReconnect"
			// The request is taken before the room's membership changes, so a
			// join pressed here stays busy until the room joins. Waiting on a
			// directory that is away is not in flight, so that press is disabled.
			busy={!waitsOnDirectory && (pressedHere || joiningNow)}
			disabled={waitsOnDirectory}
			waiting={!restore && wait.seconds > 0}
			field={field}
			onPress={recover}
		>
			{ROOM_PRESS[way]}
		</ComposerPress>
	);
	return {
		press,
		why: refusal?.room === room.key ? refusal.why : refused,
		wait: restore ? null : wait.said,
		closed: directoryAway || pressedHere || !joiningNow,
	};
}

/** The press itself. A busy press keeps the keyboard, so when it goes with
 * the keyboard on it, the keyboard moves on to `field`. */
export function ComposerPress(
	{ id, busy, busyLabel, disabled = false, waiting = false, field, onPress, children }: {
		id: string;
		busy: boolean;
		busyLabel?: string;
		disabled?: boolean;
		/** Barred through a wait. The press keeps the keyboard, and says so. */
		waiting?: boolean;
		field: RefObject<HTMLElement | null>;
		onPress: () => void;
		children: ReactNode;
	},
) {
	const button = useRef<HTMLButtonElement>(null);
	useFocusHandOn(button, field);
	return (
		<Button
			ref={button}
			id={id}
			data-arrival="rise"
			type="button"
			busy={busy}
			busyLabel={busyLabel}
			disabled={disabled}
			aria-disabled={waiting || undefined}
			onClick={onPress}
		>
			{children}
		</Button>
	);
}
