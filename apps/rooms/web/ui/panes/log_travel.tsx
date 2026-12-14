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
// over the row that is leaving its place, and never past the end of a log
// that scrolls, where it would lengthen what the log can scroll. A row that
// grew starts where it stood, and that can be past the end: `overhang` says
// how far, for whoever reads where the log ends. What a row gained is never
// drawn over the row after it either: it is let out as the two part.

import { Component, type RefObject } from "react";
import { fillIn, pace, still } from "../motion.ts";
import { outOfMain } from "../../../lib/room/thread_line.ts";
import type { Item } from "../conversation.ts";

/** A main-chat post follows the sender's own new line. A reply filed only
 * in a thread cannot move the main conversation off its reading position. */
export function followsLogEnd(pinned: boolean, grew: boolean, latest: Item | undefined): boolean {
	return pinned || (grew && latest?.kind === "chat" && latest.mine && !outOfMain(latest.place));
}

/** How long a move takes and how it eases. */
export type Timing = ReturnType<typeof pace>;

/** One row as it stood, and what each of its parts said. */
type Stood = { box: DOMRect; said: readonly string[] };
/** The rows near the reader before a change. */
export type LogStanding = ReadonlyMap<Element, Stood>;

/** The part of the log a reader can see: what the window shows of the region
 * the log stands in. */
function view(log: Element): { top: number; bottom: number } {
	const box = (log.parentElement ?? log).getBoundingClientRect();
	return { top: Math.max(box.top, 0), bottom: Math.min(box.bottom, globalThis.innerHeight) };
}

/** The first of `all` that ends at or below `line`. They stand in order down
 * the log, so it is found by halving, and a long log costs no more than a
 * short one. */
function firstEndingFrom(all: ArrayLike<Element>, line: number): number {
	let first = 0;
	let after = all.length;
	while (first < after) {
		const middle = (first + after) >> 1;
		if (all[middle].getBoundingClientRect().bottom < line) first = middle + 1;
		else after = middle;
	}
	return first;
}

/** Where a reader is in a log: the first thing they can see, and what share
 * of it is above what they see. It is a chat line where the row holds
 * lines, and the row otherwise. A share holds when the text wraps anew at
 * another width, where a distance would not. */
export type Place = { at: Element; above: number };

/** The reader's place in `log`, or null when no row is in view. */
export function place(log: Element | null): Place | null {
	if (log == null) return null;
	const { top } = view(log);
	const row = log.children[firstEndingFrom(log.children, top + 1)];
	if (row == null) return null;
	const lines = row.querySelectorAll("[data-chat-line]");
	const at = lines[firstEndingFrom(lines, top + 1)] ?? row;
	const box = at.getBoundingClientRect();
	return { at, above: box.height > 0 ? Math.max(0, top - box.top) / box.height : 0 };
}

/** How far `log` must scroll to put the reader back at `kept`, or null when
 * what they were reading has left the log. `page` says the page is what
 * scrolls: the log's region then rises with its lines, and the reader sees
 * the log from the top of the window once it has. */
export function awayFrom(log: Element | null, kept: Place, page: boolean): number | null {
	if (log == null || !kept.at.isConnected) return null;
	const box = kept.at.getBoundingClientRect();
	return box.top + kept.above * box.height - (page ? 0 : view(log).top);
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
 * row before them does, and start no lower than `end`. The row before them
 * may start farther off than they do, and then it stands over their place:
 * each is covered down to that row's edge, and let out as the edge passes.
 *
 * A row that grew at its end, with a row that stood before after it, starts
 * drawn over that row by what it gained. That much of its bottom is under
 * the row after it, and comes out as the two part. */
export function planTravel(rows: readonly TravelRow[], screen: number, end: number): TravelStart[] {
	const room = (row: TravelRow) => Math.max(0, end - row.now.bottom);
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
		const by = stood[next] ?? Math.min(before, room(rows[next - 1]));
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

/** How close to the log's end still counts as reading its newest line. A row
 * drawn farther past the end than this, and counted as log, would read as the
 * reader having left the end. */
export const NEAR_END = 80;

/** How far from the end a reader can be and stand at it, for a scroll
 * position a fractional pixel short. */
const AT_END = 2;

/** Whether a reader `remaining` pixels from the log's end is still reading
 * its newest line, given whether their last scroll moved toward older lines.
 * A slow scroll up starts inside `NEAR_END`, and a row that changes under it
 * must not pull it back, so a move toward older lines leaves the end however
 * near it still is. At the end itself nothing leaves it: a log that shrinks
 * under its reader moves the scroll up with it. */
export function readingEnd(remaining: number, movedUp: boolean): boolean {
	return remaining <= AT_END || (remaining < NEAR_END && !movedUp);
}

/** How far the region a log scrolls in reports itself longer than it is. A
 * scroll region counts what is drawn in it, so a row drawn past the region's
 * end lengthens it until the row arrives. Every row in motion is measured: a row
 * can still be past the end when a line lands after it. */
export function overhang(log: Element | null): number {
	const last = log?.lastElementChild;
	if (log == null || last == null) return 0;
	let farthest = -Infinity;
	for (const move of log.getAnimations({ subtree: true })) {
		const row = move.effect instanceof KeyframeEffect ? move.effect.target : null;
		if (row?.parentElement === log) farthest = Math.max(farthest, row.getBoundingClientRect().bottom);
	}
	if (farthest === -Infinity) return 0;
	const end = endOf(log) + (parseFloat(getComputedStyle(last).marginBottom) || 0);
	return Math.max(0, Math.floor(farthest - end));
}

/** The place a new row drawn lower would lengthen what the log can scroll:
 * the end of a log that scrolls, where the log puts the bottom of its last
 * row, whatever move the row is on, and under it the clear the log keeps for
 * the composer's band. The last row's own margin is left as room. A log that
 * cuts off what passes its end, as the page that scrolls whole does, has no
 * such place. */
function endOf(log: Element): number {
	const style = getComputedStyle(log);
	if (style.overflowY === "clip") return Infinity;
	const last = log.lastElementChild;
	const resting = last == null ? 0 : last.getBoundingClientRect().bottom - underway(last);
	return resting + (parseFloat(style.paddingBottom) || 0);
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
	for (const [row, box] of rowsNear(log)) {
		if (box.bottom <= top || box.top >= bottom) continue;
		for (const bubble of row.querySelectorAll<HTMLElement>(":scope > .stack > [data-chat-line]")) {
			const id = bubble.dataset.chatLine;
			if (id !== undefined && ids.has(id)) fillIn(bubble, .65);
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
export type Planned = { far: number; run: (timing: Timing) => void };

/** Read the moves of `log`'s rows before any of them starts. Every part of
 * one answer to a change keeps one pace, so a caller that moves more than
 * these rows reads each part's `far` first and runs them all at the pace of
 * the farthest. */
export function planned(log: Element, stood: LogStanding): Planned {
	const { top, bottom } = view(log);
	const rows = rowsNear(log);
	const end = endOf(log);
	const starts = planTravel(
		rows.map(([row, now]) => {
			const was = stood.get(row)?.box ?? null;
			return { was, now, reflows: reflows(row), underway: was == null ? 0 : underway(row) };
		}),
		bottom - top,
		end,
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

/** Draw `row` `by` from where it stands, and let it travel there. */
export function move(row: Element, by: number, timing = pace(by)): void {
	if (Math.abs(by) < 1) return;
	row.animate([{ transform: `translateY(${by}px)` }, { transform: "translateY(0)" }], {
		...timing,
		composite: "add",
	});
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
	drawn: Readonly<Record<string, unknown>>;
	into: RefObject<LogStanding | null>;
}> {
	override getSnapshotBeforeUpdate(before: Readonly<LogStood["props"]>): LogStanding | null {
		const { log, conversation, drawn } = this.props;
		if (conversation == null || before.conversation !== conversation) return null;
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
