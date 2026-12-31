// Whether the reader can write in the conversation, and what its message box
// says when they cannot.
import { useState } from "react";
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
import { type RoomPlace, roomPlace } from "../store/rooms.ts";
import { directOpening, headedToWrite, peerReplaced, writingPhase } from "../store/writing.ts";
import { dirStanding } from "../text.ts";

/** What the composer shows of writing in a conversation. */
interface Look {
	/** Whether the field has its room, or folds away while it is empty. */
	readonly tall: boolean;
	/** Where the reader stands in the room, or null in any other conversation. */
	readonly place: RoomPlace | null;
	/** What the box says. An open directory can have something to say too, when
	 * its connection does. */
	readonly why: string;
}
export interface Writing extends Look {
	/** Whether a line can go. */
	readonly open: boolean;
	/** Whether this is the last look, kept while Rooms goes on to the next. */
	readonly held: boolean;
}
type Settled = Look & { readonly key: string };

/** The look to draw: `now` once the conversation has settled. On the way
 * between two looks the last one stays, so the composer moves once, to where
 * it ends. A wait long enough to show says so in the room the field already
 * had. A conversation first seen on its way has no last look and takes `now`,
 * which is where it is headed. */
export function writingLook(last: Settled | null, now: Settled, between: boolean, waitShown: boolean): Settled {
	if (!between || last?.key !== now.key) return now;
	return waitShown ? { ...now, tall: last.tall } : last;
}

/** Where the reader stands with writing in `conv`. A join or an opening says
 * nothing until it has run long enough to be a wait. */
export function useWriting(conv: Conv | null): Writing {
	const phase = useRoomsState((state) => conv == null ? "closed" : writingPhase(state, conv));
	const headed = useRoomsState((state) => conv != null && headedToWrite(state, conv));
	const place = useRoomPlace(conv);
	// A drop reports its directory as not connected at once, and most come back.
	// So that is a look to settle on only once it has lasted.
	const away = place === "away";
	const waitShown = useProgress(
		away || phase === "between",
		conv?.type === "dm" ? PRESENTATION.busy : PRESENTATION.connection,
		away ? `${conv?.key} away` : conv?.key,
	);
	const between = away ? !waitShown : phase === "between";
	const why = useRoomsState((state) => {
		if (conv == null || (phase === "between" && !waitShown)) return "";
		return said(state, conv) ||
			(phase === "open" ? "" : dirStanding(state.dirs.get(conv.dir)?.session ?? "disconnected"));
	});
	const [settled, setSettled] = useState<Settled | null>(null);
	const now: Settled = { key: conv?.key ?? "", tall: phase === "between" ? headed : phase === "open", place, why };
	if (
		!between &&
		(settled?.key !== now.key || settled.tall !== now.tall || settled.place !== place || settled.why !== why)
	) setSettled(now);
	const look = writingLook(settled, now, between, waitShown);
	return { ...look, open: phase === "open", held: between && !waitShown };
}

function said(state: Readonly<State>, conv: Conv): string {
	// Paused is not read-only, so this does not say read-only. The bar above
	// carries the state and its reason, and this says what the box cannot do.
	if (!sessionPermits(state, "observeWorkspace")) return cannotSendPaused;
	if (conv.type === "dm" && directOpening(state, conv)) return openingDirect(conv.id);
	if (!sessionPermits(state, "interactWorkspace")) return cannotSendReadOnly;
	switch (conv.type) {
		case "directory": {
			const dir = state.dirs.get(conv.dir);
			return dir == null || dir.session === "connected" ? "" : dir.statusText;
		}
		case "dm":
			return directSaid(state, conv);
		case "room":
			return roomSaid(state, conv);
	}
}

function directSaid(state: Readonly<State>, conv: DmConv): string {
	switch (conv.line.state) {
		case "closed":
			return cannotSendDmClosed;
		case "uncertain":
			return failureSaid(DIRECT_UNCERTAIN);
		default:
			return peerReplaced(state, conv) ? cannotSendRegistrationEnded : "";
	}
}

function roomSaid(state: Readonly<State>, conv: RoomConv): string {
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
			return cannotSendJoining;
		// The directory's own standing says it.
		case "away":
			return "";
		case "join":
		case "retry":
		case "access":
			return roomIssue(conv) ||
				(conv.held && place === "access" ? cannotSendNotInPrivateRoom : cannotSendNotInRoom);
	}
}
