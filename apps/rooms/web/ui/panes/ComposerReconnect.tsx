// What stands in the composer's send slot while the conversation cannot take a
// line because its room is not joined: the join or its retry. It is the same
// press the conversation offers elsewhere, so the slot says what the page
// already says, where a reader who meant to write is looking. A closed direct
// line's press stands there too (`DirectReconnectPlaces.tsx`).
//
// A join the reader did not start stands there only once its progress shows,
// so a join that ends at once does not flash a press. One they pressed, here
// or on the room card, stays until the join has run (`room_join_press.ts`),
// and when it ends with
// the room joined, the keyboard moves on to the field the send slot serves,
// as a typing field's does when it goes (`TerminalOpened.tsx`).
import { type ReactNode, type RefObject, useLayoutEffect, useRef } from "react";
import {
	composerJoin,
	composerJoining,
	composerRestoreAccess,
	composerRetryJoining,
} from "../../../lib/text/controls.ts";
import { Button } from "../Button.tsx";
import type { Conv } from "../conversation.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsState } from "../hooks.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { recoveryRejoinByName } from "../../../lib/text/settings.ts";
import { roomInvitationEnded, roomJoiningNow, roomJoinUncertain, spentInvitationPath } from "../store/rooms.ts";
import { PHASE_SAID } from "../text.ts";
import { useRoomJoinPress } from "../room_join_press.ts";

/** Whether the press stands while a join may be under way: at once for one
 * the reader pressed, and for any other once its progress shows. */
export function joinPressShown(joiningNow: boolean, progressShown: boolean, pressed: boolean): boolean {
	return !joiningNow || progressShown || pressed;
}

/** The press that stands in the send's place, or null for the send. `field`
 * is the composer's field, which the keyboard moves to once a join pressed
 * here has joined the room. */
export function useComposerReconnect(
	conv: Conv | null,
	nick: string,
	canInteract: boolean,
	field: RefObject<HTMLElement | null>,
): ReactNode {
	const browser = useRoomsBrowser();
	const press = useRoomJoinPress(conv);
	const room = conv?.type === "room" ? conv : null;
	const dirs = useRoomsState((state) => state.dirs);
	const joiningNow = room != null && roomJoiningNow(room, dirs);
	const joiningProgress = useProgress(joiningNow, PRESENTATION.connection, conv?.key);
	if (
		room == null || room.membership === "joined" || !canInteract ||
		!joinPressShown(joiningNow, joiningProgress, press.busy)
	) {
		return null;
	}
	// Waiting on a directory that is not connected: there is nothing to press.
	const directoryAway = room.membership === "joining" && !joiningNow;
	// A join whose outcome is unknown is retried as it stands, so a private
	// room entered by invitation needs no link restored first.
	const uncertain = roomJoinUncertain(room);
	// A spent invitation to a listed room is rejoined by name from here, as
	// the card does. Any other spent invitation needs the card's link.
	const byName = roomInvitationEnded(room) && spentInvitationPath(room, dirs.get(room.dir)) === "name";
	const restore = (roomInvitationEnded(room) && !byName) || (!uncertain && room.held && room.linkToken == null);
	const recover = () => {
		if (press.busy) return;
		if (restore) {
			browser.aboutConversation("capabilities");
			return;
		}
		void press.join()?.then((refused) => {
			if (refused !== "") browser.toast("failure", refused);
		});
	};
	return (
		<JoinPress
			// A press here or on the room card is busy until its join has run.
			// Waiting on a directory that is away is not in flight, so that
			// press is disabled.
			busy={!directoryAway && (press.busy || joiningNow)}
			disabled={directoryAway}
			field={field}
			onPress={recover}
		>
			{directoryAway
				? PHASE_SAID.disconnected
				: joiningNow
				? composerJoining
				: restore
				? composerRestoreAccess
				: byName
				? recoveryRejoinByName
				: nick === "" && !uncertain
				? composerJoin
				: composerRetryJoining}
		</JoinPress>
	);
}

/** The press itself. A busy press keeps the keyboard, so when it goes with
 * the keyboard on it, the keyboard moves on to `field`. */
export function JoinPress(
	{ busy, disabled, field, onPress, children }: {
		busy: boolean;
		disabled: boolean;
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
		<Button ref={button} id="roomReconnect" type="button" busy={busy} disabled={disabled} onClick={onPress}>
			{children}
		</Button>
	);
}
