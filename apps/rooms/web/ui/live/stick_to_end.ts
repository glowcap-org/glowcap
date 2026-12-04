// A scrolling record whose newest content is at the end. While the reader is
// at the end, new content and a step that opens or closes keep the end in
// view. A reader who scrolled up is never moved, and is offered the way back
// once something newer lands below them. The rule for when a reader has left
// the end is the log's own, and so is how a change moves what it displaces
// (`record_travel.ts`).
import { type RefObject, useCallback, useLayoutEffect, useRef, useState } from "react";
import { lessMotion } from "../motion.ts";
import { readingEnd } from "../panes/log_travel.tsx";
import { type RecordStanding, travelRecord } from "./record_travel.ts";

type View = Pick<Element, "scrollHeight" | "scrollTop" | "clientHeight">;

/** How a reader stands in `view` after a scroll from `lastTop`: whether they
 * still follow the end, and whether anything has passed under the top edge. */
export function standing(view: View, lastTop: number): { following: boolean; under: boolean } {
	const remaining = view.scrollHeight - view.scrollTop - view.clientHeight;
	return { following: readingEnd(remaining, view.scrollTop < lastTop), under: view.scrollTop > 0 };
}

/** The scrolling element's ref and scroll handler, whether content stands
 * under its top edge, whether newer content landed below a reader who left
 * the end, the way back to it, and the place a `RecordStood` leaves its
 * reading of a change, answered once the scroll is set. `content` changes
 * when what the element holds does. */
export function useStickToEnd<E extends HTMLElement>(content: unknown): {
	ref: RefObject<E | null>;
	onScroll: () => void;
	under: boolean;
	behind: boolean;
	toEnd: () => void;
	stood: RefObject<RecordStanding | null>;
} {
	const ref = useRef<E | null>(null);
	const following = useRef(true);
	const lastTop = useRef(0);
	const drawn = useRef(false);
	const stood = useRef<RecordStanding | null>(null);
	const [under, setUnder] = useState(false);
	const [behind, setBehind] = useState(false);
	const onScroll = useCallback(() => {
		const element = ref.current;
		if (element == null) return;
		const now = standing(element, lastTop.current);
		lastTop.current = element.scrollTop;
		following.current = now.following;
		setUnder(now.under);
		if (now.following) setBehind(false);
	}, []);
	useLayoutEffect(() => {
		const element = ref.current;
		if (element == null) return;
		if (following.current) element.scrollTop = element.scrollHeight;
		else if (drawn.current) setBehind(true);
		drawn.current = true;
		lastTop.current = element.scrollTop;
		setUnder(element.scrollTop > 0);
		const was = stood.current;
		stood.current = null;
		if (was != null) travelRecord(element, was);
	}, [content]);
	// A step that opens or closes changes the height after the content
	// changed, so the end is kept on every change of size too.
	useLayoutEffect(() => {
		const element = ref.current;
		if (element == null || typeof ResizeObserver === "undefined") return;
		const watch = new ResizeObserver(() => {
			if (following.current) element.scrollTop = element.scrollHeight;
		});
		watch.observe(element);
		for (const child of element.children) watch.observe(child);
		return () => watch.disconnect();
	}, [content]);
	const toEnd = useCallback(() => {
		const element = ref.current;
		if (element == null) return;
		following.current = true;
		setBehind(false);
		element.scrollTo({ top: element.scrollHeight, behavior: lessMotion() ? "instant" : "smooth" });
	}, []);
	return { ref, onScroll, under, behind, toEnd, stood };
}
