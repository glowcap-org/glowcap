// A bar over the rows it is about, which stays in reach while it is held.

import { type RefObject, useLayoutEffect, useRef } from "react";
import { pace, still } from "../motion.ts";

/** Open and close the bar to what it holds, so the rows under it move with it.
 * While `held`, mark it `data-stuck` when rows pass under it. The list around it
 * has its height as `--held`, and a control that takes the focus scrolls clear
 * of the bar by that much. */
export function useHeldBar(held: boolean): RefObject<HTMLDivElement | null> {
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
			list.style.setProperty("--held", `${bar.offsetHeight}px`);
		});
		sized.observe(bar);
		return () => sized.disconnect();
	}, []);

	useLayoutEffect(() => {
		const bar = ref.current;
		if (bar == null) return;
		const from = opening.current?.playState === "running" ? bar.offsetHeight : height.current;
		opening.current?.cancel();
		const to = height.current = bar.offsetHeight;
		bar.parentElement?.style.setProperty("--held", `${to}px`);
		if (from == null || from === to || still()) return;
		opening.current = bar.animate(
			[{ height: `${from}px`, overflow: "clip" }, { height: `${to}px`, overflow: "clip" }],
			pace(to - from),
		);
	});

	useLayoutEffect(() => {
		const bar = ref.current;
		if (!held || bar == null) return;
		// Its sheet sticks it a pixel past the edge, so it is cut only while stuck.
		const cut = new IntersectionObserver(
			([{ boundingClientRect, rootBounds }]) =>
				bar.toggleAttribute("data-stuck", rootBounds != null && boundingClientRect.top < rootBounds.top),
			{ root: bar.closest(".ops-main"), threshold: 1 },
		);
		cut.observe(bar);
		return () => {
			cut.disconnect();
			bar.removeAttribute("data-stuck");
		};
	}, [held]);
	return ref;
}
