// The reader's place in the conversation's log: whether they follow its end,
// the line they are reading, and where each conversation was left. It also
// owns what the page owes them while a layer covers it or the layout has
// turned, which is a write to the scroll position paid when it can be made.

import { type RefObject, useCallback, useLayoutEffect, useRef } from "react";
import type { Conv } from "../conversation.ts";
import type { ScrollMemory } from "../scroll_memory.ts";
import { phoneLayout } from "../store/projection.ts";
import { awayFrom, type LogStanding, overhang, type Place, place, readingEnd, stand } from "./log_travel.tsx";

export function useLogPlace(
	{ log, region, mobile, over, layered, latest, seen, positions, stood, setShowJump }: {
		log: RefObject<HTMLElement | null>;
		region: RefObject<HTMLDivElement | null>;
		mobile: boolean;
		/** The shell has drawn its list or a sheet over the page on a phone. */
		over: boolean;
		layered: boolean;
		latest: RefObject<Conv | null>;
		seen: RefObject<{ key: string | null; count: number; lastId: number | undefined }>;
		positions: RefObject<ScrollMemory>;
		stood: RefObject<LogStanding | null>;
		setShowJump: (show: boolean) => void;
	},
) {
	// Whether the reader was at the end of the conversation before whatever just
	// happened. Content growing does not raise a scroll event, so this is read at
	// scroll time and consulted afterwards: it answers "were they pinned", which is
	// the question, rather than "are they pinned now", which is always false the
	// moment a message lands.
	const pinned = useRef(true);
	// Where the last scroll left the region, so the next one says which way the
	// reader moved.
	const lastTop = useRef(0);
	// What a reader away from the end is reading. A scroll position is a
	// place only in the region and at the width it was read in.
	const reading = useRef<Place | null>(null);

	const scroller = useCallback(() => region.current, [region]);

	// How far a scroll position is from the end of the conversation, which
	// leaves out what a row of the log on its way to its place is drawn past
	// it (`overhang`).
	const fromEnd = useCallback((e: Element, top: number): number => {
		return e.scrollHeight - overhang(log.current) - top - e.clientHeight;
	}, []);
	const atBottom = useCallback((): boolean => {
		const e = scroller();
		return !e || readingEnd(fromEnd(e, e.scrollTop), false);
	}, [scroller, fromEnd]);

	// Whether the scroll the reader just made leaves them reading the end.
	const scrolledToEnd = useCallback((e: Element): boolean => {
		const movedUp = e.scrollTop < lastTop.current;
		lastTop.current = e.scrollTop;
		return readingEnd(fromEnd(e, e.scrollTop), movedUp);
	}, [fromEnd]);

	// Defer scroll writes until the reader can see the conversation again.
	const covered = over || layered;
	const coveredNow = useRef(covered);
	coveredNow.current = covered;
	const owed = useRef<"end" | number | null>(null);

	const toEnd = useCallback((e: Element): void => {
		if (coveredNow.current) {
			owed.current = "end";
			return;
		}
		const reach = overhang(log.current);
		e.scrollTop = reach === 0 ? e.scrollHeight : e.scrollHeight - reach - e.clientHeight;
	}, []);

	// Everything that puts the end of the conversation back on screen comes
	// through here: the composer changing height, the keyboard settling, the jump
	// button, arriving somewhere new, and a row that grew where it stands.
	const keepLatestInView = useCallback((force?: boolean) => {
		const e = scroller();
		if (!e || latest.current === null || !(force || pinned.current)) return;
		toEnd(e);
		pinned.current = true;
		setShowJump(false);
	}, [scroller, toEnd]);

	// What the reader's scroll says: whether they are still at the end, and
	// where this conversation has been left. Away from the end it also says
	// what they are reading, found by halving the log's rows.
	const heard = useCallback((e: Element) => {
		pinned.current = scrolledToEnd(e);
		reading.current = pinned.current ? null : place(log.current);
		if (seen.current.key) positions.current.remember(seen.current.key, e.scrollTop);
		if (pinned.current) setShowJump(false);
	}, [scrolledToEnd]);

	// Rewrapping at the layout breakpoint changes the scroll offset of a
	// line. Restore the same fraction of that line, even under a sheet.
	const wasCovered = useRef(false);
	const coveredOver = useRef<string | null>(null);
	const lastMobile = useRef(mobile);
	useLayoutEffect(() => {
		const e = scroller();
		const turned = lastMobile.current !== mobile;
		lastMobile.current = mobile;
		if (e && turned) {
			const kept = pinned.current ? null : reading.current;
			const by = kept && awayFrom(log.current, kept);
			// A recalled position this visit has not shown yet stays owed, and
			// goes to the new region as one recalled after the turn would. Any
			// other position owed was one in the region that scrolled before.
			const recalled = kept === null && !pinned.current && typeof owed.current === "number";
			if (!recalled) {
				if (typeof owed.current === "number") owed.current = null;
				if (by == null) keepLatestInView(true);
				else if (covered) owed.current = e.scrollTop + by;
				else e.scrollTop += by;
			}
			lastTop.current = e.scrollTop;
		}
		if (!wasCovered.current && covered) {
			coveredOver.current = seen.current.key;
			if (e && e.scrollTop !== lastTop.current) heard(e);
		}
		if (wasCovered.current && !covered) {
			const due = owed.current;
			owed.current = null;
			if (e && latest.current !== null && seen.current.key === latest.current.key) {
				if (coveredOver.current === seen.current.key) stood.current ??= stand(log.current);
				if (typeof due === "number") {
					e.scrollTop = due;
					pinned.current = atBottom();
					lastTop.current = e.scrollTop;
					setShowJump(!pinned.current && seen.current.count > 0);
				} else keepLatestInView(due === "end");
			}
		}
		wasCovered.current = covered;
	}, [covered, scroller, mobile, heard, atBottom, keepLatestInView]);

	useLayoutEffect(() => {
		const own = region.current;
		if (!own) return;
		const onScroll = () => {
			if (!coveredNow.current && phoneLayout() === mobile) heard(own);
		};
		const resize = new ResizeObserver(() => keepLatestInView());
		resize.observe(own);
		own.addEventListener("scroll", onScroll, { passive: true });
		return () => {
			own.removeEventListener("scroll", onScroll);
			resize.disconnect();
		};
	}, [region, heard, mobile, keepLatestInView]);

	return {
		pinned,
		lastTop,
		reading,
		scroller,
		fromEnd,
		atBottom,
		owed,
		coveredNow,
		coveredOver,
		toEnd,
		keepLatestInView,
	};
}
