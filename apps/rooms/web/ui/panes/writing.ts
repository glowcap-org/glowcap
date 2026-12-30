// Whether the reader can write in the conversation, and what its message box
// says when they cannot.
import { DIRECT_UNCERTAIN } from "../../../lib/failure_data.ts";
import {
	cannotSendBridgeReadOnly,
	cannotSendDmClosed,
	cannotSendJoining,
	cannotSendNotInPrivateRoom,
	cannotSendNotInRoom,
	cannotSendOffBridge,
	cannotSendPaused,
	cannotSendReadOnly,
	cannotSendReadOnlySeat,
	cannotSendRegistrationEnded,
	cannotSendWatching,
} from "../../../lib/text/conversation.ts";
import { failureSaid } from "../../../lib/text/failure.ts";
import { openingDirect } from "../../../lib/text/managed_session.ts";
import { roomBridgeName } from "../../../lib/text/room_authority.ts";
import { type Conv, type DmConv, type RoomConv, roomIssue } from "../conversation.ts";
import { useRoomPlace, useRoomsState } from "../hooks.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { sessionPermits, type State } from "../store/projection.ts";
import { roomPlace } from "../store/rooms.ts";
import { directOpening, mayWrite, peerReplaced } from "../store/writing.ts";
import { dirStanding } from "../text.ts";

/** Whether a line can go, and what the box says about it. An open directory
 * can have something to say too, when its connection does. */
export interface Writing {
	readonly open: boolean;
	readonly why: string;
}

/** Where the reader stands with writing in `conv`. A join or an opening says
 * nothing until it has run long enough to be a wait. */
export function useWriting(conv: Conv | null): Writing {
	const open = useRoomsState((state) => conv != null && mayWrite(state, conv));
	const opening = useRoomsState((state) => conv?.type === "dm" && directOpening(state, conv));
	const openingShown = useProgress(opening, PRESENTATION.busy, conv?.key);
	const place = useRoomPlace(conv);
	const joiningShown = useProgress(place === "joining", PRESENTATION.connection, conv?.key);
	const why = useRoomsState((state) => {
		if (conv == null) return "";
		return said(state, conv, openingShown, joiningShown) ||
			(open ? "" : dirStanding(state.dirs.get(conv.dir)?.session ?? "disconnected"));
	});
	return { open, why };
}

function said(state: Readonly<State>, conv: Conv, openingShown: boolean, joiningShown: boolean): string {
	// Paused is not read-only, so this does not say read-only. The bar above
	// carries the state and its reason, and this says what the box cannot do.
	if (!sessionPermits(state, "observeWorkspace")) return cannotSendPaused;
	if (openingShown) return openingDirect(conv.id);
	if (!sessionPermits(state, "interactWorkspace")) return cannotSendReadOnly;
	switch (conv.type) {
		case "directory": {
			const dir = state.dirs.get(conv.dir);
			return dir == null || dir.session === "connected" ? "" : dir.statusText;
		}
		case "dm":
			return directSaid(state, conv);
		case "room":
			return roomSaid(state, conv, joiningShown);
	}
}

function directSaid(state: Readonly<State>, conv: DmConv): string {
	switch (conv.line.state) {
		case "closed":
			return cannotSendDmClosed;
		case "uncertain":
			return directOpening(state, conv) ? "" : failureSaid(DIRECT_UNCERTAIN);
		default:
			return peerReplaced(state, conv) && !directOpening(state, conv) ? cannotSendRegistrationEnded : "";
	}
}

function roomSaid(state: Readonly<State>, conv: RoomConv, joiningShown: boolean): string {
	const place = roomPlace(state, conv);
	switch (place) {
		case "posts":
			return "";
		// A read-only seat on a bridged room is the bridge running one way, so
		// it is said in the bridge's terms: no invitation would change it.
		case "reads":
			return conv.bridge == null ? cannotSendReadOnlySeat : cannotSendBridgeReadOnly(conv.bridge.badge);
		case "watching":
			return cannotSendWatching;
		case "unlinked":
			return cannotSendOffBridge(roomBridgeName(conv.bridge));
		case "joining":
		case "away":
			return joiningShown ? cannotSendJoining : "";
		case "join":
		case "retry":
		case "access":
			return roomIssue(conv) ||
				(conv.held && place === "access" ? cannotSendNotInPrivateRoom : cannotSendNotInRoom);
	}
}
