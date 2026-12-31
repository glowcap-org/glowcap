// The opened view's record answers a change the way the conversation's log
// does (`message/log_travel.tsx`): what a change moved travels to its new place,
// and a new row is let out as the rows before it pass. A card short of its
// full height grows instead. Then the part under the record, its status or
// its field, travels down with the card's edge and lets out the record's new
// end on the way, so the foot of the card is never seen to jump.
import { Component, type RefObject } from "react";
import { move, pace, still, type Timing } from "../behavior/motion.ts";
import { type LogStanding, planned, stand } from "../message/log_travel.tsx";

/** Where the record and its card stood before a change: the rows the record
 * draws, the parts of the card, how far below the record's top its foot
 * stood, the record's top, and the card's bottom. */
export type RecordStanding = {
	rows: LogStanding | null;
	parts: LogStanding | null;
	foot: number | null;
	record: number;
	card: number;
};

/** The list a record's body draws its rows in, if it draws one. */
function recordRows(scroll: Element): Element | null {
	return scroll.querySelector(":scope > .record-body > :is(ol, .thread-log)");
}

/** The rows a reader of a record reads, which stay where they are on screen as
 * others change. A terminal's rows are read and never travel. */
export function readRows(scroll: Element): Element | null {
	return recordRows(scroll) ?? scroll.querySelector(":scope > .record-body > .live-terminal");
}

/** What moves around a record that scrolls: the list a body draws its rows
 * in, if it draws one, the card's parts, the record's foot, and the card. */
function around(
	scroll: Element,
): { rows: Element | null; parts: Element | null; foot: Element | null; card: Element | null } {
	return {
		rows: recordRows(scroll),
		parts: scroll.closest(".modal-body"),
		foot: scroll.parentElement?.querySelector(":scope > .scroll-foot") ?? null,
		card: scroll.closest(".modal-card"),
	};
}

/** Where the record's top and the card's bottom stand now, and how far below
 * the record's top its foot stands, which a move of the record itself leaves
 * alone. */
function edges(
	scroll: Element,
	card: Element | null,
	foot: Element | null,
): { record: number; card: number; foot: number | null } {
	const record = scroll.getBoundingClientRect().top;
	const below = foot?.getBoundingClientRect().top;
	return { record, card: card?.getBoundingClientRect().bottom ?? 0, foot: below == null ? null : below - record };
}

/** How a record answers a change: whether the card's parts travel, whether
 * the record's rows travel within it, and how far the card's edge is let
 * down. A card that shrank draws nothing past its new edge, so a foot sent
 * from below it would come in cut off, and its parts stand where they now
 * are. Rows travel inside a record that stayed where it stood. A record the
 * card moved carries its rows along, and a move of their own on top of that
 * would carry them twice. */
export function recordMoves(
	was: { record: number; card: number },
	now: { record: number; card: number },
): { parts: boolean; rows: boolean; edge: number } {
	const grew = now.card - was.card;
	return { parts: grew > -1, rows: Math.abs(now.record - was.record) < 1, edge: Math.max(0, grew) };
}

/** Where the record that scrolls in `scroll` stands now, for a change about
 * to be drawn, or null when a move started from it would be unwanted or unseen. */
export function standRecord(scroll: Element | null): RecordStanding | null {
	if (scroll == null || still()) return null;
	const { rows, parts, foot, card } = around(scroll);
	return { rows: stand(rows), parts: stand(parts), ...edges(scroll, card, foot) };
}

/** Send the record's rows and the card's parts from where they stood to
 * where they now stand, once the record's scroll is set. */
export function travelRecord(scroll: Element, stood: RecordStanding): void {
	const { rows, parts, foot, card } = around(scroll);
	// Read before any move starts, since a move draws the record elsewhere.
	const now = edges(scroll, card, foot);
	const moves = recordMoves(stood, now);
	const footBy = now.foot != null && stood.foot != null ? stood.foot - now.foot : 0;
	const partMoves = moves.parts && parts != null && stood.parts != null ? planned(parts, stood.parts) : null;
	const rowMoves = moves.rows && rows != null && stood.rows != null ? planned(rows, stood.rows) : null;
	// The card's parts, its foot, its edge and the record's rows answer one
	// change, so they keep the pace of the farthest move, or the edge would
	// open ahead of the foot it is let down with.
	const timing = pace(Math.max(Math.abs(footBy), moves.edge, partMoves?.far ?? 0, rowMoves?.far ?? 0));
	partMoves?.run(timing);
	if (moves.parts && foot != null) move(foot, footBy, timing);
	rowMoves?.run(timing);
	if (card != null) letDown(card, moves.edge, timing);
}

/** Draw the card's edge `by` above where it now stands, and let it down as
 * its foot travels, its corners rounded as the card's are. */
export function letDown(card: Element, by: number, timing: Timing): void {
	if (by < 1) return;
	const style = getComputedStyle(card);
	const round = `round 0 0 ${style.borderBottomRightRadius} ${style.borderBottomLeftRadius}`;
	const edge = (at: number) => `inset(-100vmax 0 ${at}px 0 ${round})`;
	card.animate([{ clipPath: edge(by) }, { clipPath: edge(0) }], timing);
}

/** Reads the record at the one moment before React changes it, which only a
 * class component is given, and leaves the reading for the owner of the
 * scroll to answer once it has set the scroll. `drawn` is what the record
 * draws, and the reading is taken only when that is replaced. */
export class RecordStood extends Component<{
	scroll: RefObject<HTMLElement | null>;
	drawn: unknown;
	into: RefObject<RecordStanding | null>;
}> {
	override getSnapshotBeforeUpdate(before: Readonly<RecordStood["props"]>): RecordStanding | null {
		return before.drawn === this.props.drawn ? null : standRecord(this.props.scroll.current);
	}
	override componentDidUpdate(_props: unknown, _state: unknown, stood: RecordStanding | null): void {
		if (stood != null) this.props.into.current = stood;
	}
	override render(): null {
		return null;
	}
}
