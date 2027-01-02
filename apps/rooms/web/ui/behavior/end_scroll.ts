// A region that scrolls and whose newest content is at its end: the
// conversation's log and an opened record. It holds one child, and the child
// clips what is drawn past its own end (`.end-scroll` in workarea.css), so a
// row on its way to its place never lengthens what the region scrolls.
//
// A reader is at the end or is reading a line. A reader at the end is kept
// there by a write made after layout and before paint, on every change of
// size, so no frame shows them short of it. A reader's own scroll is told
// from a change of content by what they could see when they made it: how far
// it left them from the end last drawn, and which way it moved the line they
// were reading.
//
// Away from the end the line stays where it is on screen. Content that lands
// below it moves nothing. Browsers with scroll anchoring hold it when content
// above it changes, and `hold` does so for the rest.

import { type RefObject, useCallback, useLayoutEffect, useMemo, useRef, useState } from "react";
import { move, pace, still } from "./motion.ts";

/** How near the end a reader who scrolls down to it is taken the rest of the
 * way when something lands. */
const NEAR_END = 80;
/** How long after a scroll the region may still be gliding. Writing its
 * position would stop a glide the reader started with a finger. */
export const GLIDING = 120;

/** Whether the browser itself holds what a reader sees as content changes. */
const anchors = globalThis.CSS?.supports("overflow-anchor", "auto");

/** Whether a reader is at the end after a scroll that `moved` them down the
 * content, or up it when negative. `left` is how far the end last drawn is
 * below them. A scroll up leaves the end however near it still is, or a slow
 * one could never start, except where the content shrank and took the reader
 * up with its end. */
export function readsEnd(was: boolean, moved: number, left: number): boolean {
	if (moved > 0) return left <= NEAR_END;
	return moved < 0 ? left < 1 : was;
}

/** What a reader away from the end is reading: the first thing in view, where
 * the layout puts it, how many pixels of it are above what they see, and what
 * share of it that is. */
type Reading = { at: HTMLElement; top: number; past: number; share: number };

/** Where a conversation was left away from its end: a line and how far past its
 * top the reader is, which is negative above it, and the scroll position for a
 * log that holds no line. */
export type Left = { line: string | null; past: number; top: number };

/** The first of `all` that ends at or below `line`. They stand in order down
 * the region, so it is found by halving, and a long log costs no more than a
 * short one. */
export function firstEndingFrom(all: ArrayLike<Element>, line: number): number {
	let first = 0;
	let after = all.length;
	while (first < after) {
		const middle = (first + after) >> 1;
		if (all[middle].getBoundingClientRect().bottom < line) first = middle + 1;
		else after = middle;
	}
	return first;
}

/** Where the layout puts the top of `at` in what `region` scrolls, whatever
 * move is drawing it elsewhere, or null when it is no longer there. */
function topIn(region: Element, at: HTMLElement): number | null {
	let top = 0;
	for (let box: Element | null = at; box !== region;) {
		if (!(box instanceof HTMLElement)) return null;
		top += box.offsetTop;
		box = box.offsetParent;
	}
	return top;
}

/** Where what a reader sees of `region` begins. */
function edgeOf(region: Element): number {
	return Math.max(region.getBoundingClientRect().top, 0) + 1;
}

/** The stack in a speaker's row, shared by the log and thread views. */
export function messageStack(row: Element): Element | null {
	const stack = row.lastElementChild;
	return stack?.classList.contains("stack") ? stack : null;
}

/** Most small scrolls stay within the same line. Check its current box
 * first, since a resize or a line arriving above can move it too. */
function atEdge(rows: Element, edge: number, previous: HTMLElement | undefined): Element | null {
	if (previous?.dataset.chatLine != null && rows.contains(previous)) {
		const box = previous.getBoundingClientRect();
		if (box.top < edge && edge <= box.bottom) return previous;
	}
	const row = rows.children[firstEndingFrom(rows.children, edge)];
	if (row == null) return null;
	// Search the stack in place. Its name, line asides and timestamp
	// are not anchors.
	const parts = messageStack(row)?.children;
	if (parts == null) return row;
	for (let i = firstEndingFrom(parts, edge); i < parts.length; i++) {
		if (parts[i].hasAttribute("data-chat-line")) return parts[i];
	}
	return row;
}

/** What a reader of `region` is reading in `rows`, a chat line where the row
 * holds lines and the row otherwise. */
function readingIn(region: Element, rows: Element | null, previous: Reading | null): Reading | null {
	if (rows == null) return null;
	const at = atEdge(rows, edgeOf(region), previous?.at);
	if (!(at instanceof HTMLElement)) return null;
	const top = topIn(region, at);
	if (top == null) return null;
	const past = region.scrollTop - top;
	return { at, top, past, share: Math.max(0, past) / Math.max(1, at.offsetHeight) };
}

/** The place a reader leaves `region` at. A row can reach into view with none of
 * its lines, and a row has no name to come back to, so the place is then told
 * from the next line, or from the last one. */
function leftAt(region: Element, read: Reading | null): Left {
	const place = { line: null, past: 0, top: region.scrollTop };
	if (read?.at.dataset.chatLine != null) return { ...place, line: read.at.dataset.chatLine, past: read.past };
	const lines = region.querySelectorAll<HTMLElement>("[data-chat-line]");
	const line = lines[Math.min(firstEndingFrom(lines, edgeOf(region)), lines.length - 1)];
	const top = line == null ? null : topIn(region, line);
	return top == null ? place : { ...place, line: line.dataset.chatLine ?? null, past: region.scrollTop - top };
}

/** The scroll position of the region's end, as its child is laid out. A child
 * drawn elsewhere by a move does not change it. */
function endOf(region: Element): number {
	const body = region.firstElementChild;
	const height = body instanceof HTMLElement ? body.offsetHeight : region.scrollHeight;
	return Math.max(0, height - region.clientHeight);
}

/** What a view does about its scroll. These keep their identity. */
export interface EndScrollActs {
	/** Record a pending scroll before the outgoing rows are replaced. */
	leave: () => void;
	/** Put the reader where they left this content, or at its end. */
	arrive: (left: Left | undefined) => void;
	/** Something new is at the end. The reader's own brings them to it. */
	landed: (own: boolean) => void;
	/** The content was just laid out anew. A view that reads where its rows
	 * now stand calls this first. */
	hold: () => void;
	/** Bring the reader to the end, seen to go there. */
	toEnd: () => void;
}

/** One region that scrolls to its end. */
interface EndScroll {
	/** Whether content stands above what the region shows. */
	under: boolean;
	/** Whether newer content waits below a reader away from the end. */
	behind: boolean;
	acts: EndScrollActs;
}

/** Owns the scroll position of `region`. `rows` finds the element whose
 * children are the rows a reader reads, and `left` hears where the reader
 * now is, undefined at the end. Both keep their identity. */
export function useEndScroll(
	region: RefObject<HTMLElement | null>,
	rows: (region: HTMLElement) => Element | null,
	drawn: boolean,
	left?: (where: Left | undefined) => void,
): EndScroll {
	const ended = useRef(true);
	const glide = useRef<Animation | undefined>(undefined);
	const reading = useRef<Reading | null>(null);
	// The position, end and width last answered, and when the reader last moved.
	const seen = useRef({ top: 0, end: 0, width: 0, moved: -Infinity });
	// How far content above the line has pushed it since the last write, in a
	// browser that leaves that to the page, and the write that waits for a
	// glide to end.
	const owed = useRef(0);
	const later = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
	const [under, setUnder] = useState(false);
	const [behind, setBehind] = useState(false);

	/** Take the reader to be where the region now is. */
	const settle = useCallback((element: HTMLElement) => {
		const top = element.scrollTop;
		reading.current = readingIn(element, rows(element), reading.current);
		seen.current = { ...seen.current, top, end: endOf(element), width: element.clientWidth };
		setUnder(top > 1);
		if (ended.current) setBehind(false);
		left?.(ended.current ? undefined : leftAt(element, reading.current));
	}, [rows, left]);

	/** Count what changed above the line since it was read. */
	const shifted = useCallback((element: HTMLElement) => {
		const read = reading.current;
		const top = anchors || read == null ? null : topIn(element, read.at);
		if (read == null || top == null) return;
		owed.current += top - read.top;
		read.top = top;
	}, []);

	/** Take in where the reader has scrolled since the region was last
	 * answered. A browser moves the region before it tells of the scroll, so
	 * this is asked of the region and not of the event. */
	const follow = useCallback((element: HTMLElement, leaving = false) => {
		// At a new width the place shown is where the turn moved the reader to,
		// and not the one they were at.
		if (element.clientWidth !== seen.current.width) return;
		shifted(element);
		const { top, end } = seen.current;
		const by = element.scrollTop - top;
		if (Math.abs(by) < .5) return;
		// A browser that holds the line moves the region with it, which moves
		// the reader past nothing.
		const read = reading.current;
		const at = anchors && read != null ? topIn(element, read.at) : null;
		const moved = read != null && at != null ? element.scrollTop - at - read.past : by;
		if (Math.abs(moved) < .5) return;
		const atEnd = readsEnd(ended.current, moved, Math.min(end, endOf(element)) - element.scrollTop);
		if (leaving) {
			// Before React replaces the rows only memory needs updating. The
			// incoming conversation will set the controls and position.
			left?.(atEnd ? undefined : leftAt(element, readingIn(element, rows(element), read)));
			return;
		}
		seen.current.moved = performance.now();
		ended.current = atEnd;
		if (ended.current) owed.current = 0;
		settle(element);
		// `place` answers the end the content has now, and draws it.
		seen.current.end = end;
	}, [settle, shifted, left, rows]);

	/** Put the region where its reader is: at the end, or on their line. */
	const place = useCallback(() => {
		const element = region.current;
		if (element == null || element.clientHeight === 0) return;
		const { width, moved } = seen.current;
		const read = reading.current;
		const end = endOf(element);
		// Dismissing a keyboard can uncover the end without a scroll event.
		if (ended.current || element.clientWidth === width && end - element.scrollTop < 1) {
			ended.current = true;
			if (Math.abs(element.scrollTop - end) >= 1) element.scrollTop = end;
			owed.current = 0;
			settle(element);
		} else if (element.clientWidth !== width) {
			// Text wraps anew at another width, where a share of the line holds
			// and a distance would not.
			const top = read && topIn(element, read.at);
			if (read != null && top != null) element.scrollTop = top + read.share * read.at.offsetHeight;
			ended.current = end - element.scrollTop < 1;
			owed.current = 0;
			settle(element);
		} else {
			shifted(element);
			clearTimeout(later.current);
			if (owed.current !== 0) {
				const wait = GLIDING - (performance.now() - moved);
				if (wait > 0) later.current = setTimeout(place, wait);
				else {
					element.scrollTop += owed.current;
					owed.current = 0;
					settle(element);
				}
			}
			// The line and the position stay as the reader left them, so a write
			// the browser makes to hold the line is not taken for a scroll.
			seen.current.end = end;
			setUnder(element.scrollTop > 1);
		}
	}, [region, settle, shifted]);

	const hold = useCallback(() => {
		const element = region.current;
		if (element == null || element.clientHeight === 0) return;
		follow(element);
		place();
	}, [region, follow, place]);

	useLayoutEffect(() => {
		const element = region.current;
		if (!drawn || element == null) return;
		seen.current.width = element.clientWidth;
		const onScroll = () => follow(element);
		element.addEventListener("scroll", onScroll, { passive: true });
		const watch = new ResizeObserver(hold);
		const watchChildren = () => {
			for (const child of element.children) watch.observe(child);
		};
		watch.observe(element);
		watchChildren();
		// A child that failed to draw is replaced when it is tried again.
		const children = new MutationObserver(watchChildren);
		children.observe(element, { childList: true });
		return () => {
			element.removeEventListener("scroll", onScroll);
			watch.disconnect();
			children.disconnect();
			clearTimeout(later.current);
			glide.current?.cancel();
			glide.current = undefined;
		};
	}, [region, drawn, follow, hold]);

	const acts = useMemo<EndScrollActs>(() => {
		const end = (glides: boolean) => {
			const element = region.current;
			if (element == null) return;
			const far = Math.min(endOf(element) - element.scrollTop, element.clientHeight);
			ended.current = true;
			place();
			const body = element.firstElementChild;
			// The position is the end at once, so content that lands on the way
			// cannot leave the reader short of it. Only the drawing glides.
			if (glides && body != null && !still()) {
				glide.current?.cancel();
				glide.current = move(body, far, pace(far));
			}
		};
		return {
			leave: () => {
				const element = region.current;
				if (element != null && element.clientHeight > 0) follow(element, true);
			},
			arrive: (where) => {
				// The next conversation reuses the column but owns its own motion.
				glide.current?.cancel();
				glide.current = undefined;
				clearTimeout(later.current);
				const element = region.current;
				if (element == null) return;
				if (where == null) return end(false);
				const line = where.line == null
					? null
					: element.querySelector<HTMLElement>(`[data-chat-line="${CSS.escape(where.line)}"]`);
				const top = line && topIn(element, line);
				owed.current = 0;
				element.scrollTop = top == null ? where.top : top + where.past;
				// A region that grew since can show the end from the place it was left.
				ended.current = endOf(element) - element.scrollTop < 1;
				settle(element);
				if (!ended.current) setBehind(true);
			},
			landed: (own) => {
				if (own) return end(false);
				hold();
				if (!ended.current) setBehind(true);
			},
			hold,
			toEnd: () => end(true),
		};
	}, [region, settle, place, hold, follow]);
	return { under, behind, acts };
}
