// Where the rows of a log stand on screen, read before React changes the log
// and answered after it: a row the change moved travels to its new place.
//
// A line that lands moves every row above it by its own height in one frame.
// Here those rows cover that distance over a few frames, and the line rises
// with them from behind the composer. Nothing waits. The log is laid out and
// scrolled at once, and only the drawing trails it.
//
// Each move adds to whatever move is still running, so lines that land close
// together carry the rows on and never restart them. A new row is never drawn
// over the row that is leaving its place. A row may be drawn past the log's
// end, where the log clips it (`end_scroll.ts`). What a row gained is never
// drawn over the row after it either: it is let out as the two part.

import { Component, type RefObject } from "react";
import { firstEndingFrom, messageStack } from "../behavior/end_scroll.ts";
import { fillIn, move, pace, still, type Timing } from "../behavior/motion.ts";
import { outOfMain } from "../../../lib/room/thread_line.ts";
import type { Item } from "../state/chat/conversation.ts";

/** Whether `latest` is the reader's own post in the main chat, which brings
 * them to it. A reply filed only in a thread cannot move the main
 * conversation off its reading position. */
export function ownPost(latest: Item | undefined): boolean {
	return latest?.kind === "chat" && latest.mine && !outOfMain(latest.place);
}

/** Whether any of `items` is drawn in the main chat, and not only in a thread. */
export function anyInMain(items: readonly Item[]): boolean {
	return items.some((item) => item.kind !== "chat" || !outOfMain(item.place));
}

/** One row as it stood, and what each of its parts said. */
type Stood = { box: DOMRect; said: readonly string[] };
/** The rows near the reader before a change. */
export type LogStanding = ReadonlyMap<Element, Stood>;

/** The part of the log a reader can see: what the window shows of the region
 * the log stands in. */
function view(log: Element): { top: number; bottom: number } {
	const box = (log.closest(".end-scroll") ?? log.parentElement ?? log).getBoundingClientRect();
	return { top: Math.max(box.top, 0), bottom: Math.min(box.bottom, globalThis.innerHeight) };
}

/** The rows within one screen of what the reader sees, first to last. A row
 * farther off cannot travel into view. */
function rowsNear(log: Element): [Element, DOMRect][] {
	const { top, bottom } = view(log);
	const screen = bottom - top;
	const all = log.children;
	const first = firstEndingFrom(all, top - screen);
	const rows: [Element, DOMRect][] = [];
	for (let at = first; at < all.length; at++) {
		const box = all[at].getBoundingClientRect();
		if (box.top > bottom + screen) break;
		rows.push([all[at], box]);
	}
	return rows;
}

/** A row that says `data-motion="reflow"` changes size where it stands. Every
 * other row grows at its end, as a group does when a line joins it. */
function reflows(row: Element): boolean {
	return row.getAttribute("data-motion") === "reflow";
}

/** Where the rows of `log` stand now, for a change about to be drawn, or null
 * when a move started from it would be unwanted or unseen. */
export function stand(log: Element | null): LogStanding | null {
	if (log == null || still()) return null;
	const stood = new Map<Element, Stood>();
	for (const [row, box] of rowsNear(log)) {
		stood.set(row, { box, said: reflows(row) ? [...row.children].map((part) => part.textContent ?? "") : [] });
	}
	return stood;
}

/** One row for planning a move: where it stood, or null when it is new, where
 * the log puts it now, and how far the moves still running draw it from there. */
export type TravelRow = {
	was: { top: number; bottom: number } | null;
	now: { top: number; bottom: number };
	reflows: boolean;
	underway: number;
};

/** Where a row starts its move. It is drawn `by` from its place. `covered` of
 * its top is not drawn, and that much is let out evenly until the move is
 * `until` of the way there. `under` of its bottom is not drawn, and is let
 * out over the whole move. A row is covered at one edge at most: a row that
 * joined at its top, and one that stood before at its bottom. */
type TravelStart = { by: number; covered: number; until: number; under: number };

/** Where each row starts, first row to last.
 *
 * A row that stood before starts where it stood. One that moved farther than
 * `screen` is at a different place in the log, and is drawn there.
 *
 * New rows that land together move together. With a row that stood before
 * after them, they move as it does. At the end of the log they move as the
 * row before them does. The row before them may start farther off than the
 * one after, and then it stands over their place:
 * each is covered down to that row's edge, and let out as the edge passes.
 *
 * A row that grew at its end, with a row that stood before after it, starts
 * drawn over that row by what it gained. That much of its bottom is under
 * the row after it, and comes out as the two part. */
export function planTravel(rows: readonly TravelRow[], screen: number): TravelStart[] {
	/** How far each row that stood before is drawn from its place as it starts. */
	const stood = rows.map((row) => {
		if (row.was == null) return null;
		const moved = row.reflows ? row.was.bottom - row.now.bottom : row.was.top - row.now.top;
		return row.underway + (Math.abs(moved) > screen ? 0 : moved);
	});
	const starts: TravelStart[] = [];
	let before = 0;
	for (let at = 0; at < rows.length;) {
		const drawn = stood[at];
		if (drawn != null) {
			starts.push({ by: drawn - rows[at].underway, covered: 0, until: 1, under: 0 });
			before = drawn;
			at++;
			continue;
		}
		let next = at;
		while (next < rows.length && stood[next] == null) next++;
		const by = stood[next] ?? before;
		const over = before - by;
		const top = rows[at].now.top;
		for (; at < next; at++) {
			const covered = Math.max(0, over - (rows[at].now.top - top));
			starts.push({ by, covered, until: covered > 0 ? covered / over : 1, under: 0 });
		}
	}
	for (let at = 0; at + 1 < rows.length; at++) {
		const row = rows[at];
		if (row.was == null || row.reflows || rows[at + 1].was == null) continue;
		const gained = starts[at].by - starts[at + 1].by;
		starts[at].under = Math.max(0, Math.min(gained, row.now.bottom - row.now.top));
	}
	return starts;
}

/** How far a row is drawn from where the log puts it, by moves still running. */
function underway(row: Element): number {
	return row.getAnimations().length === 0 ? 0 : new DOMMatrixReadOnly(getComputedStyle(row).transform).m42;
}

/** Fade the new bubbles in place while their rows travel. Existing messages
 * in the same group keep their ink. */
export function fadeAppendedMessages(log: HTMLElement, appended: readonly Item[]): void {
	if (still()) return;
	const ids = new Set(
		appended.filter((item) => item.kind === "chat" && !item.restored).map((item) => String(item.id)),
	);
	if (ids.size === 0) return;
	const { top, bottom } = view(log);
	// Appends are at the tail. Walk back only until all new lines are
	// accounted for, even when one speaker has a long stack.
	for (const [row, box] of rowsNear(log).reverse()) {
		if (box.bottom <= top || box.top >= bottom) continue;
		const stack = messageStack(row);
		if (stack == null) continue;
		for (let part = stack.lastElementChild; part != null; part = part.previousElementSibling) {
			const id = part.getAttribute("data-chat-line");
			if (id == null || !ids.delete(id)) continue;
			fillIn(part, .65);
			if (ids.size === 0) return;
		}
	}
}

/** Send each row from where it stood to where the log now puts it. */
export function travel(log: Element, stood: LogStanding): void {
	const moves = planned(log, stood);
	moves.run(pace(moves.far));
}

/** The moves that take the rows of `log` from where they stood to where it
 * now puts them: how far the farthest goes, and `run`, which starts them all. */
type Planned = { far: number; run: (timing: Timing) => void };

/** Read the moves of `log`'s rows before any of them starts. Every part of
 * one answer to a change keeps one pace, so a caller that moves more than
 * these rows reads each part's `far` first and runs them all at the pace of
 * the farthest. */
export function planned(log: Element, stood: LogStanding): Planned {
	const { top, bottom } = view(log);
	const rows = rowsNear(log);
	const starts = planTravel(
		rows.map(([row, now]) => {
			const was = stood.get(row)?.box ?? null;
			return { was, now, reflows: reflows(row), underway: was == null ? 0 : underway(row) };
		}),
		bottom - top,
	);
	const far = Math.max(0, ...starts.map((start) => Math.max(Math.abs(start.by), start.covered, start.under)));
	return {
		far,
		run: (timing) =>
			rows.forEach(([row, box], at) => {
				const { by, covered, until, under } = starts[at];
				move(row, by, timing);
				uncover(row, "top", covered, until, timing);
				uncover(row, "bottom", under, 1, timing);
				const was = stood.get(row);
				if (was != null && reflows(row)) reveal(row, was, box, timing);
			}),
	};
}

/** Everything of a row past the one edge it is covered at is drawn, however
 * far it reaches. */
const REACH = "-100vmax";

/** Draw `row` with `covered` of it hidden at `edge`, let out evenly until the
 * move is `until` of the way there. */
function uncover(row: Element, edge: "top" | "bottom", covered: number, until: number, timing: Timing): void {
	if (covered < 1) return;
	const inset = (by: number) =>
		edge === "top" ? `inset(${by}px ${REACH} ${REACH} ${REACH})` : `inset(${REACH} ${REACH} ${by}px ${REACH})`;
	const open = { clipPath: inset(0) };
	row.animate(
		[
			{ clipPath: inset(covered), offset: 0 },
			...(until < 1 ? [{ ...open, offset: until }] : []),
			{ ...open, offset: 1 },
		],
		timing,
	);
}

/** A row that grew where it stands opens from the box it was, and a part of
 * it that says something new fades in. A row that shrank is drawn as it is. */
function reveal(row: Element, was: Stood, box: DOMRect, timing: Timing): void {
	const up = Math.max(0, box.height - was.box.height);
	const out = Math.max(0, box.width - was.box.width);
	if (up >= 1 || out >= 1) {
		const round = getComputedStyle(row).borderRadius;
		row.animate(
			[{ clipPath: `inset(${up}px ${out}px 0 0 round ${round})` }, { clipPath: `inset(0 round ${round})` }],
			timing,
		);
	}
	[...row.children].forEach((part, at) => {
		const said = was.said[at];
		if (said != null && said !== (part.textContent ?? "")) part.animate([{ opacity: 0 }, { opacity: 1 }], timing);
	});
}

/** Reads the log at the one moment before React changes it, which only a
 * class component is given, and leaves the reading for the owner of the
 * scroll position to answer once that position is set. `drawn` is what the
 * log is given to draw, and the reading is taken when one of those is
 * replaced within one conversation, so a keystroke costs no layout. A change
 * the log draws from its own reading of the store is drawn where it lands. */
export class LogStood extends Component<{
	log: RefObject<HTMLElement | null>;
	conversation: string | null;
	leave: (conversation: string) => void;
	drawn: Readonly<Record<string, unknown>>;
	into: RefObject<LogStanding | null>;
}> {
	override getSnapshotBeforeUpdate(before: Readonly<LogStood["props"]>): LogStanding | null {
		const { log, conversation, drawn } = this.props;
		if (before.conversation !== conversation) {
			// The browser may have moved the log without delivering scroll yet.
			if (before.conversation != null) before.leave(before.conversation);
			return null;
		}
		if (conversation == null) return null;
		if (Object.keys(drawn).every((name) => drawn[name] === before.drawn[name])) return null;
		return stand(log.current);
	}
	override componentDidUpdate(_props: unknown, _state: unknown, stood: LogStanding | null): void {
		// A row that changes size where it stands may have taken the reading
		// for this commit, and a commit this component read nothing in keeps it.
		if (stood != null) this.props.into.current = stood;
	}
	override render(): null {
		return null;
	}
}
