// What stands in the composer's send slot while the conversation cannot take a
// line because its room is not joined: the join or its retry. It is the same
// press the conversation offers elsewhere, so the slot says what the page
// already says, where a reader who meant to write is looking. A closed direct
// line's press stands there too (`DirectReconnectPlaces.tsx`).
import { type ReactNode, useState } from "react";
import {
	composerJoin,
	composerJoining,
	composerRestoreAccess,
	composerRetryJoining,
} from "../../../lib/text/controls.ts";
import { Button } from "../Button.tsx";
import type { Conv } from "../conversation.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { actionRefusal } from "../error_text.ts";
import { useRoomsState } from "../hooks.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { roomJoiningNow } from "../store/rooms.ts";
import { PHASE_SAID } from "../text.ts";

/** The press that stands in the send's place, or null for the send. */
export function useComposerReconnect(
	conv: Conv | null,
	nick: string,
	canInteract: boolean,
): ReactNode {
	const browser = useRoomsBrowser();
	const session = useRoomsSession();
	const [recovering, setRecovering] = useState(false);
	const room = conv?.type === "room" ? conv : null;
	const dirs = useRoomsState((state) => state.dirs);
	const joiningNow = room != null && roomJoiningNow(room, dirs);
	const joiningProgress = useProgress(joiningNow, PRESENTATION.connection, conv?.key);
	if (room == null || room.membership === "joined" || !canInteract || (joiningNow && !joiningProgress)) {
		return null;
	}
	// Waiting on a directory that is not connected: there is nothing to press.
	const directoryAway = room.membership === "joining" && !joiningNow;
	const restore = room.held && room.linkToken == null;
	const recover = () => {
		if (recovering) return;
		if (restore) {
			browser.aboutConversation("capabilities");
			return;
		}
		setRecovering(true);
		void actionRefusal(() => session.recoverRoom(room.key)).then((refused) => {
			if (refused !== "") browser.toast("failure", refused);
			setRecovering(false);
		});
	};
	return (
		<Button
			id="roomReconnect"
			type="button"
			busy={recovering || joiningNow}
			disabled={recovering || room.membership === "joining"}
			onClick={recover}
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
		</Button>
	);
}
