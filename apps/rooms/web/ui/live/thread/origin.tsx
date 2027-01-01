// Where each turn of an agent's session was asked, under the line that asked
// it. A turn begins from a line in the room's own conversation that names the
// bot, from a line posted in the session, or from the bot's schedule, and the
// session's lines mix all three. Only the first was read by every member, so
// the mark tells a reader of the session which one each was. In a direct
// conversation, it names the composer that sent the ask. A check-in no one
// asked marks the agent's own line.
//
// The mark sits under the line, small, where a group's time sits. Its words
// say where, so a screen reader reads them, unlike the time beside them.
import type { ReactNode } from "react";
import type { LineRef } from "../../../../lib/live/line_ref.ts";
import type { Thread } from "../../../../lib/live/thread.ts";
import { DIRECT_SESSION_PLACE } from "../../../../lib/room/thread_line.ts";
import {
	liveAskedDirect,
	liveAskedDirectSession,
	liveAskedHere,
	liveAskedInRoom,
	liveAskedSchedule,
} from "../../../../lib/text/live_opened.ts";
import type { ChatItem, Item } from "../../state/chat/conversation.ts";
import { Icon, type IconName } from "../../controls/icons.tsx";
import type { LineAside } from "../../message/conversation_parts.ts";

/** Where a line asked a turn: in the room, in the session, in a direct
 * conversation, or as the agent's own line on a scheduled check-in. */
type AskOrigin = "room" | "here" | "direct" | "direct-session" | "schedule";

const ICONS: Readonly<Record<AskOrigin, IconName>> = {
	room: "group",
	here: "session",
	direct: "direct",
	"direct-session": "session",
	schedule: "clock",
};

/** The names a line referenced as `ref` goes by in a conversation's history:
 * its author with its id, and its author with when it was said. */
export function refKeys(ref: LineRef): readonly string[] {
	const from = ref.from.toLowerCase();
	return [`${from}#${ref.id}`, `${from}@${ref.at}`];
}

/** A durable id distinguishes lines from the same sender in the same
 * millisecond. Older local rows without that id can only be matched by time. */
function itemKey(item: ChatItem): string {
	const from = item.from.toLowerCase();
	const id = item.lineId ?? item.number;
	return id == null ? `${from}@${item.at}` : `${from}#${id}`;
}

/** Whether `item` is one of the lines `keys` names. */
export function named(keys: ReadonlySet<string>, item: ChatItem): boolean {
	return keys.has(itemKey(item));
}

/** The retained turns whose agent line is absent from this reader's log.
 * A withdrawn line still occupies its place in history. */
export function missingTurns(thread: Thread, history: readonly Item[]) {
	const absent = new Set(thread.turns.flatMap(({ line }) => line == null ? [] : refKeys(line)));
	for (const item of history) {
		if (item.kind === "chat") absent.delete(itemKey(item));
	}
	return thread.turns.filter(({ line }) => line == null || refKeys(line).every((key) => absent.has(key)));
}

/** Each line that began one of `thread`'s turns, by its keys: an ask, or the
 * agent's line on a turn its schedule began. */
function beginnings(thread: Thread): ReadonlyMap<string, "ask" | "schedule"> {
	const marked = new Map<string, "ask" | "schedule">();
	for (const turn of thread.turns) {
		const refs = turn.asked === "schedule" ? (turn.line == null ? [] : [turn.line]) : turn.asks;
		const kind = turn.asked === "schedule" ? "schedule" : "ask";
		for (const ref of refs) for (const key of refKeys(ref)) marked.set(key, kind);
	}
	return marked;
}

/** Where `item` began a turn, by the lines `marked` holds, or null when it
 * began none. */
function originOf(
	marked: ReadonlyMap<string, "ask" | "schedule">,
	item: ChatItem,
	direct: boolean,
): AskOrigin | null {
	const kind = marked.get(itemKey(item));
	if (kind == null) return null;
	if (kind === "schedule") return "schedule";
	if (direct) return item.place?.kind === DIRECT_SESSION_PLACE ? "direct-session" : "direct";
	return item.place?.kind === "in" ? "here" : "room";
}

/** What the mark says, naming the room by its name. */
function originWords(origin: AskOrigin, room: string): string {
	switch (origin) {
		case "room":
			return liveAskedInRoom(room);
		case "here":
			return liveAskedHere(room);
		case "direct":
			return liveAskedDirect;
		case "direct-session":
			return liveAskedDirectSession;
		case "schedule":
			return liveAskedSchedule;
	}
}

/** The aside the session's log stands under each line: where it asked a turn
 * of `thread`, in the room `room` names, or nothing. A null `room` is a direct
 * conversation. */
export function originAside(thread: Thread, room: string | null): LineAside {
	const marked = beginnings(thread);
	return (item): ReactNode => {
		const origin = originOf(marked, item, room == null);
		if (origin == null) return null;
		return (
			<span className="live-ask-where" data-asked={origin}>
				<Icon name={ICONS[origin]} size={12} />
				{originWords(origin, room ?? "")}
			</span>
		);
	};
}
