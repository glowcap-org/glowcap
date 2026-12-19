// The log's layout pass: history in, the list of things to draw out.
//
// One pass over the history, and a pure function: `blocksOf` turns a list of
// lines into the list of things to draw. Each line decides whether it needs a
// day heading above it, whether it joins the row before it, and where the
// unread rule falls, from the list alone. Nothing carries between renders, so
// nothing can be left over from the conversation before, and nothing here
// parses: what a line carries besides words was read once when it entered
// the store and rides on the line as a field.

import { type ChatItem, type Item, silencedByIgnore } from "./conversation.ts";
import { type LineAct, outOfMain, readPrepare, readSet } from "../../lib/room/thread_line.ts";
import { dayLabel, fmtTime, GROUP_WINDOW_MS } from "./text.ts";
import { onlyYou } from "../../lib/text/conversation.ts";
import { dayKey, logActionLine, logActLine, logNoticeLine, logSettingToggled } from "../../lib/text/log.ts";

/** A run of lines from one speaker, as the log groups them. */
export interface Group {
	from: string;
	mine: boolean;
	items: ChatItem[];
	/** Whether this group's stamp says something the one above it did not.
	 *
	 * A stamp answers "when". Down a back-and-forth every change of speaker
	 * opens a group, and those are seconds apart, so every group printing one
	 * gave a column of the same four characters saying nothing after the first.
	 * It is printed where it differs; where it is not, the answer is the stamp
	 * a row or two above. A day heading or the unread rule starts the reckoning
	 * again, because across either of those the same clock time is a different
	 * time. */
	showTime: boolean;
}

export type SysLine = {
	key: string;
	text: string;
	presence?: Extract<Item, { kind: "sys" }>["presence"];
};

export type Block =
	| { kind: "day"; key: string; label: string }
	| { kind: "unread"; key: string }
	| { kind: "banner"; key: string; className: string; text: string; who?: string }
	/** Consecutive system lines of one kind, drawn as one run. Local lines share
	 * a single "Only you"; shared announcements share one centred stretch. */
	| { kind: "span"; key: string; className: string; who?: string; lines: SysLine[] }
	| { kind: "group"; key: string; group: Group };

/** The short mark on a line that never left this tab. Shared banners carry
 * none: they already sit in the room's centre, which is the default. One mark
 * names a whole run, so a packed stretch of local answers is still one aside. */
export const ONLY_YOU = onlyYou;

type Span = Extract<Block, { kind: "span" }>;

/** Where a log stands: which of the conversation's items it shows, and for an
 * agent's thread, the names its settings and their values go by, which its act
 * lines say. */
export interface LogPlace {
	shows(item: Item): boolean;
	setting?(id: string, value: string | boolean): { name: string; value: string } | null;
}

/** The main stream, which leaves a thread's own lines to the thread. */
export const MAIN_PLACE: LogPlace = { shows: (item) => item.kind !== "chat" || !outOfMain(item.place) };

/** An act line's words, naming a setting as `place` names it. */
function actWords(from: string, act: LineAct, place: LogPlace): string {
	const set = act.verb === "set" ? readSet(act.body) : null;
	const value = set == null ? "" : typeof set.value === "boolean" ? logSettingToggled(set.value) : set.value;
	const named = set == null ? null : place.setting?.(set.id, set.value) ?? { name: set.id, value };
	return logActLine(from, act.verb, named, act.verb === "set" && readPrepare(act.body));
}

/** Everything the log draws for one conversation, in order.
 *
 * A day heading, a banner, or the unread rule ends whatever row was open, which
 * is what keeps a stack of bubbles from spanning a divider. Consecutive system
 * lines of the same kind join the open run instead of starting a new one. */
export function blocksOf(
	history: readonly Item[],
	rule: number | null,
	ignored: ReadonlySet<string>,
	place: LogPlace = MAIN_PLACE,
): Block[] {
	const blocks: Block[] = [];
	let day = "";
	let open: Group | null = null;
	let openAt = 0;
	let span: Span | null = null;
	let ruled = false;
	const breakRow = () => {
		open = null;
		openAt = 0;
		span = null;
	};

	const intoSpan = (className: string, who: string | undefined, item: Item & { text: string }) => {
		const line: SysLine = { key: "b-" + item.id, text: item.text };
		if (item.kind === "sys" && item.presence != null) line.presence = item.presence;
		if (span !== null && span.className === className) {
			span.lines.push(line);
			return;
		}
		breakRow();
		span = { kind: "span", key: "s-" + item.id, className, who, lines: [line] };
		blocks.push(span);
	};

	for (const item of history) {
		// Somebody this window is not showing. Skipped here rather than filtered
		// out of the history, because the history is what the room said and this is
		// a decision about what to look at — the lines are still there, and
		// unignoring shows them without asking the room for anything.
		if (silencedByIgnore(item, ignored)) continue;
		// A thread's own lines belong to its thread. The store keeps them, and the
		// main chat draws the thread's opener alone.
		if (!place.shows(item)) {
			// The unread rule hangs on the next line the log draws.
			if (item.id === rule) ruled = true;
			continue;
		}
		if (item.id === rule || ruled) {
			ruled = false;
			blocks.push({ kind: "unread", key: "unread" });
			breakRow();
		}
		const itemDay = dayKey(item.at);
		if (itemDay !== day) {
			day = itemDay;
			blocks.push({ kind: "day", key: "day-" + item.id, label: dayLabel(item.at) });
			breakRow();
		}
		if (item.kind === "sys") {
			if (item.audience === "here") intoSpan("sys here", ONLY_YOU, item);
			else intoSpan("sys", undefined, item);
			continue;
		}
		span = null;
		const action = (text: string) => {
			blocks.push({
				kind: "banner",
				key: "b-" + item.id,
				className: "sys action",
				text: logActionLine(item.from, text),
			});
			breakRow();
		};
		if (item.kind === "action") {
			action(item.text);
			continue;
		}
		// The command rides as text, so any client can send it without the room
		// knowing. The store read it once, with the same reader the composer
		// uses, and stamped the line; here it is a field.
		if (item.carried?.kind === "action") {
			action(item.carried.text);
			continue;
		}
		// A notice keeps its author, because it is somebody speaking rather than
		// something happening. It is drawn the way every IRC client has drawn one
		// since before this app existed, and that is also what tells a reader why
		// it arrived without lighting anything up.
		if (item.carried?.kind === "notice") {
			blocks.push({
				kind: "banner",
				key: "n-" + item.id,
				className: "sys notice",
				text: logNoticeLine(item.from, item.carried.text),
			});
			breakRow();
			continue;
		}
		// An act is something a member did in the thread, said as one quiet
		// line the way an action is.
		if (item.act != null) {
			blocks.push({
				kind: "banner",
				key: "a-" + item.id,
				className: "sys notice",
				text: actWords(item.from, item.act, place),
			});
			breakRow();
			continue;
		}
		if (open && open.from === item.from && item.at - openAt < GROUP_WINDOW_MS) {
			open.items.push(item);
		} else {
			open = { from: item.from, mine: item.mine, items: [item], showTime: true };
			blocks.push({ kind: "group", key: "g-" + item.id, group: open });
		}
		openAt = item.at;
	}
	let shown = "";
	for (const block of blocks) {
		if (block.kind === "day" || block.kind === "unread") {
			shown = "";
			continue;
		}
		if (block.kind !== "group") continue;
		const at = fmtTime(new Date(block.group.items[block.group.items.length - 1].at));
		block.group.showTime = at !== shown;
		shown = at;
	}
	return blocks;
}
