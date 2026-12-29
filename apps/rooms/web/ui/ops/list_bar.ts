// The bar at the head of a list, which stays in reach while its rows scroll.

import { type RefObject, useLayoutEffect, useRef } from "react";
import { pace, still } from "../motion.ts";

/** Open and close the bar to what it holds, so the rows under it move with it.
 * Mark it `data-stuck` while rows pass under it. The list around it has its
 * height as `--list-bar`, and a control that takes the focus scrolls clear of
 * the bar by that much. */
export function useListBar(): RefObject<HTMLDivElement | null> {
	const ref = useRef<HTMLDivElement>(null);
	const height = useRef<number>(null);
	const opening = useRef<Animation>(null);

	useLayoutEffect(() => {
		const bar = ref.current;
		const list = bar?.parentElement;
		if (bar == null || list == null) return;
		const sized = new ResizeObserver(() => {
			if (opening.current?.playState === "running") return;
			height.current = bar.offsetHeight;
			list.style.setProperty("--list-bar", `${bar.offsetHeight}px`);
		});
		sized.observe(bar);
		// Its sheet sticks it a pixel past the edge, so it is cut only while stuck.
		// A jump can take it from below the fold to stuck, so any part of it counts.
		const cut = new IntersectionObserver(
			(seen) => {
				const { boundingClientRect, rootBounds } = seen[seen.length - 1];
				bar.toggleAttribute("data-stuck", rootBounds != null && boundingClientRect.top < rootBounds.top);
			},
			{ root: bar.closest(".ops-main"), threshold: [0, 1] },
		);
		cut.observe(bar);
		return () => {
			sized.disconnect();
			cut.disconnect();
		};
	}, []);

	useLayoutEffect(() => {
		const bar = ref.current;
		if (bar == null) return;
		const from = opening.current?.playState === "running" ? bar.offsetHeight : height.current;
		opening.current?.cancel();
		const to = height.current = bar.offsetHeight;
		bar.parentElement?.style.setProperty("--list-bar", `${to}px`);
		if (from == null || from === to || still()) return;
		opening.current = bar.animate(
			[{ height: `${from}px`, overflow: "clip" }, { height: `${to}px`, overflow: "clip" }],
			pace(to - from),
		);
	});

	return ref;
}
