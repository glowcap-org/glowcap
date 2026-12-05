// Whether an element is on the screen or within a screenful of it. A view
// follows its object only while this holds, so a long log holds a bounded
// number of follows however many lines point at live objects.
import { type RefCallback, useCallback, useEffect, useState } from "react";

/** How far past the edge of what a reader sees still counts as near. */
const MARGIN = "100% 0px";

/** The nearest ancestor that scrolls, which the margin must be measured
 * against: an element clipped by a scrolling ancestor is not intersecting
 * its margin-extended viewport, whatever the margin says. */
function scroller(element: Element): Element | null {
	for (let up = element.parentElement; up != null; up = up.parentElement) {
		const { overflowY } = getComputedStyle(up);
		if (overflowY === "auto" || overflowY === "scroll") return up;
	}
	return null;
}

/** Calls `changed` with whether `element` is near the screen, now and at
 * every change. Returns the function that stops watching. A browser with no
 * observer says near once, because following too much costs less than never
 * drawing an object. */
export function watchNear(
	element: Element,
	changed: (near: boolean) => void,
	observe: typeof IntersectionObserver | undefined = globalThis.IntersectionObserver,
): () => void {
	if (observe == null) {
		changed(true);
		return () => {};
	}
	const observer = new observe(
		(entries) => {
			const latest = entries.at(-1);
			if (latest != null) changed(latest.isIntersecting);
		},
		{ root: scroller(element), rootMargin: MARGIN },
	);
	observer.observe(element);
	return () => observer.disconnect();
}

/** A ref for the element to watch, and whether it is near the screen. */
export function useNearScreen<E extends Element>(): [RefCallback<E>, boolean] {
	const [element, setElement] = useState<E | null>(null);
	const [near, setNear] = useState(false);
	useEffect(() => element == null ? undefined : watchNear(element, setNear), [element]);
	const ref = useCallback((next: E | null) => setElement(next), []);
	return [ref, near];
}
