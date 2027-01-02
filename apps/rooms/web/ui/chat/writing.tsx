// Whether the reader can write in the conversation on screen, and what its
// message box says when they cannot. One provider follows it for the page, so
// the title, the welcome card and the message box move together.
import { createContext, type ReactNode, useContext, useMemo, useState } from "react";
import { DIRECT_UNCERTAIN } from "../../../lib/generated/failure_codes.ts";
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
import { openingDirect } from "../../../lib/text/session_notices.ts";
import { roomBridgeName } from "../../../lib/text/room_authority.ts";
import { type Conv, type DmConv, type RoomConv, roomIssue } from "../state/chat/conversation.ts";
import { saidSession } from "../state/rooms/directory.ts";
import { useRoomPlace, useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { invariant } from "../../../lib/invariant.ts";
import { PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { fillsField } from "../state/chat/drafts.ts";
import { NO_DRAFT, sessionPermits, type State } from "../state/store.ts";
import { type RoomPlace, roomPlace } from "../state/rooms/rooms.ts";
import { directOpening, headedToWrite, peerReplaced, writingPhase } from "../state/chat/writing.ts";
import { dirStanding } from "../content/text.ts";

/** What the composer shows of writing in a conversation. */
interface Look {
	/** Whether the field has its room, or folds away while it is empty. */
	readonly tall: boolean;
	/** Where the reader stands in the room, or null in any other conversation. */
	readonly place: RoomPlace | null;
	/** What the box says. An open directory can have something to say too, when
	 * its connection does. */
	readonly why: string;
	/** Whether that reports an error, whose words the reader can copy. */
	readonly failed: boolean;
}
export interface Writing extends Look {
	/** Whether a line can go. */
	readonly open: boolean;
	/** Whether words written here are kept as a draft, which goes on through a
	 * wait. */
	readonly drafts: boolean;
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

const WritingContext = createContext<Writing | null>(null);

/** Follow writing in `conv`, the conversation on screen, for everything under
 * this. Only what reads `useWriting` draws again as it changes. */
export function WritingProvider({ conv, children }: { conv: Conv | null; children?: ReactNode }) {
	return <WritingContext value={useFollowedWriting(conv)}>{children}</WritingContext>;
}

/** Where the reader stands with writing in the conversation on screen. */
export function useWriting(): Writing {
	const writing = useContext(WritingContext);
	invariant(writing != null, "rooms: writing was read outside its provider");
	return writing;
}

/** Whether a message field folds away: when there is nothing to write in this
 * conversation (`tall`) and the field holds nothing unsent. A field that stood
 * for what it held stays once that is cleared, until the reader leaves it, so
 * it never folds from under their typing. `slot` names the draft it shows. */
export function useFolded(
	{ slot, tall, holds, focused }: { slot: string | null; tall: boolean; holds: boolean; focused: boolean },
): boolean {
	const [stood, setStood] = useState<string | null>(null);
	const stands = holds || (focused && slot != null && stood === slot);
	const standing = !tall && stands ? slot : null;
	if (standing !== stood) setStood(standing);
	return !tall && !stands;
}

/** Whether the message field of `conv` stands for a file dropped anywhere on
 * its column. The column can't tell that an emptied field is still being
 * written in, so there only the field takes the file. */
export function useColumnTakesFiles(conv: Conv | null): boolean {
	const { tall, drafts } = useWriting();
	const holds = useRoomsState((state) => conv != null && fillsField(state.drafts.get(conv.key) ?? NO_DRAFT));
	return conv != null && conv.type !== "directory" && drafts && (tall || holds);
}

/** Keep the field steady through a quick switch. A longer wait is visible
 * here even when a phone has closed the rail over the joining row. */
function useFollowedWriting(conv: Conv | null): Writing {
	const phase = useRoomsState((state) => conv == null ? "closed" : writingPhase(state, conv));
	const headed = useRoomsState((state) => conv != null && headedToWrite(state, conv));
	const permitted = useSessionPermission("interactWorkspace");
	const place = useRoomPlace(conv);
	const between = phase === "between";
	const waitShown = useProgress(between, PRESENTATION.busy, conv?.key);
	const why = useRoomsState((state) => {
		if (conv == null || (between && !waitShown)) return "";
		return said(state, conv) ||
			(phase === "open" ? "" : dirStanding(saidSession(state.dirs.get(conv.dir))));
	});
	const failed = useRoomsState((state) => why !== "" && conv != null && why === reported(state, conv));
	const [settled, setSettled] = useState<Settled | null>(null);
	// The shell also renders when a rail opens. Publish a new value only
	// when the conversation or what it allows the reader to do changes.
	const key = conv?.key ?? "";
	const open = phase === "open";
	const tall = between ? headed : open;
	const now = useMemo(() => ({ key, tall, place, why, failed }), [key, tall, place, why, failed]);
	if (!between && settled !== now) setSettled(now);
	return useMemo(() => ({
		...writingLook(settled, now, between, waitShown),
		open,
		drafts: permitted || between,
		held: between && !waitShown,
	}), [settled, now, between, waitShown, open, permitted]);
}

/** What went wrong with the way to `conv`, or nothing. */
function reported(state: Readonly<State>, conv: Conv): string {
	switch (conv.type) {
		case "directory": {
			const dir = state.dirs.get(conv.dir);
			return dir == null || saidSession(dir) === "connected" ? "" : dir.statusText;
		}
		case "dm":
			return conv.line.state === "uncertain" ? failureSaid(DIRECT_UNCERTAIN) : "";
		case "room":
			return roomIssue(conv);
	}
}

function said(state: Readonly<State>, conv: Conv): string {
	// Paused is not read-only, so this does not say read-only. The bar above
	// carries the state and its reason, and this says what the box cannot do.
	if (!sessionPermits(state, "observeWorkspace")) return cannotSendPaused;
	if (conv.type === "dm" && directOpening(state, conv)) return openingDirect(conv.id);
	if (!sessionPermits(state, "interactWorkspace")) return cannotSendReadOnly;
	switch (conv.type) {
		case "directory":
			return reported(state, conv);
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
			return reported(state, conv);
		case "live":
			return "";
		case "introducing":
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
			return reported(state, conv) ||
				(conv.held && place === "access" ? cannotSendNotInPrivateRoom : cannotSendNotInRoom);
	}
}
