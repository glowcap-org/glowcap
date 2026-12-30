// What stands in the composer's send slot while the conversation cannot take a
// line. Either its room is not joined, and the slot holds the join or its
// retry, or the reader joined a bridged room without being on its network, and
// the slot holds the link. Each is the press the conversation offers elsewhere,
// put where a reader who meant to write is looking. A closed direct line's
// press stands there too (`DirectReconnectPlaces.tsx`).
//
// A join the reader did not start stands there only once its progress shows,
// so a join that ends at once does not flash a press. One they pressed here
// stays where they pressed it until the join has run, and when it ends with
// the room joined, the keyboard moves on to the field the send slot serves,
// as a typing field's does when it goes (`TerminalOpened.tsx`).
import { type ReactNode, type RefObject, useContext, useEffect, useLayoutEffect, useRef, useState } from "react";
import { actionRefusal, SurfaceShown } from "../async_action.ts";
import {
	composerJoin,
	composerJoining,
	composerJoinRefused,
	composerLink,
	composerRestoreAccess,
	composerRetryJoining,
} from "../../../lib/text/controls.ts";
import { roomBridgeName } from "../../../lib/text/room_authority.ts";
import { useJoinWait } from "../ActionFeedback.tsx";
import { Button } from "../Button.tsx";
import { type Conv, roomIssue } from "../conversation.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomPlace, useRoomsState } from "../hooks.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { roomJoiningNow, roomJoinStopped, roomReturning } from "../store/rooms.ts";
import { PHASE_SAID } from "../text.ts";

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
	return started.seen || (issue !== "" && issue !== started.issue) ? null : started;
}

/** Whether the press stands while a join may be under way: at once for one
 * this composer started, and for any other once its progress shows. */
export function joinPressShown(joiningNow: boolean, progressShown: boolean, startedHere: boolean): boolean {
	return !joiningNow || progressShown || startedHere;
}

/** The press that stands in the send's place, or null for the send. `field`
 * is the composer's field, which the keyboard moves to once a join pressed
 * here has joined the room. `why` is the refusal a press here met, which the
 * composer's status line says until another try or the join. A reader who has
 * gone to another conversation by then, or put a list over this one, hears it
 * as a notice naming the room.
 * `wait` counts down a wait that holds the join, which bars the press.
 * `waits` says the conversation is at a stop until its reader presses, or runs
 * the join they pressed here. One that Rooms is taking back by itself is not. */
export function useComposerReconnect(
	conv: Conv | null,
	nick: string,
	canInteract: boolean,
	field: RefObject<HTMLElement | null>,
): { press: ReactNode; why: string; wait: ReactNode; waits: boolean } {
	const browser = useRoomsBrowser();
	const session = useRoomsSession();
	const [recovering, setRecovering] = useState<ReadonlySet<string>>(() => new Set());
	const [started, setStarted] = useState<StartedJoin | null>(null);
	const [refusal, setRefusal] = useState<{ room: string; why: string } | null>(null);
	const room = conv?.type === "room" ? conv : null;
	const place = useRoomPlace(conv);
	const wait = useJoinWait(room?.dir ?? "", room?.id ?? "");
	const dirs = useRoomsState((state) => state.dirs);
	const joiningNow = room != null && roomJoiningNow(room, dirs);
	const joiningProgress = useProgress(joiningNow, PRESENTATION.connection, conv?.key);
	const startedHere = started != null && started.room === room?.key;
	const joined = room != null && place !== "out";
	const issue = room == null ? "" : roomIssue(room);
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
	if (room != null && place === "unlinked" && canInteract) {
		const press = (
			<JoinPress
				busy={false}
				disabled={false}
				field={field}
				onPress={() => browser.aboutConversation("bridge")}
			>
				{composerLink(roomBridgeName(room.bridge))}
			</JoinPress>
		);
		return { press, why: "", wait: null, waits: true };
	}
	if (
		room == null || joined || !canInteract ||
		!joinPressShown(joiningNow, joiningProgress, startedHere)
	) {
		return { press: null, why: "", wait: null, waits: false };
	}
	// Waiting on a directory that is not connected: there is nothing to press.
	const directoryAway = room.membership.state === "joining" && !joiningNow;
	// A join that stopped is retried as it stands, so a private room entered by
	// invitation needs no link restored first.
	const restore = !roomJoinStopped(room) && room.held && room.linkToken == null;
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
		<JoinPress
			// The request is taken before the room's membership changes, so a
			// join pressed here stays busy until the room joins. Waiting on a
			// directory that is away is not in flight, so that press is disabled.
			busy={!directoryAway && (pressedHere || joiningNow)}
			disabled={directoryAway}
			waiting={!restore && wait.seconds > 0}
			field={field}
			onPress={recover}
		>
			{directoryAway
				? PHASE_SAID.disconnected
				: joiningNow
				? composerJoining
				: restore
				? composerRestoreAccess
				: nick === ""
				? composerJoin
				: composerRetryJoining}
		</JoinPress>
	);
	return {
		press,
		why: refusal?.room === room.key ? refusal.why : "",
		wait: restore ? null : wait.said,
		waits: !directoryAway && (pressedHere || !(joiningNow || roomReturning(room))),
	};
}

/** The press itself. A busy press keeps the keyboard, so when it goes with
 * the keyboard on it, the keyboard moves on to `field`. */
export function JoinPress(
	{ busy, disabled, waiting = false, field, onPress, children }: {
		busy: boolean;
		disabled: boolean;
		/** Barred through a wait. The press keeps the keyboard, and says so. */
		waiting?: boolean;
		field: RefObject<HTMLElement | null>;
		onPress: () => void;
		children: ReactNode;
	},
) {
	const button = useRef<HTMLButtonElement>(null);
	useLayoutEffect(() => {
		const element = button.current;
		return () => {
			if (element != null && document.activeElement === element) field.current?.focus({ preventScroll: true });
		};
	}, [field]);
	return (
		<Button
			ref={button}
			id="roomReconnect"
			data-arrival="rise"
			type="button"
			busy={busy}
			disabled={disabled}
			aria-disabled={waiting || undefined}
			onClick={onPress}
		>
			{children}
		</Button>
	);
}
