import { type RefObject, useLayoutEffect } from "react";
import { hardlyShown, still } from "./motion.ts";
import { watchParts } from "./standing_parts.ts";

/** What stands in for a tab or a page of the card still being fetched. */
const PLACEHOLDER = '[role="tabpanel"] > .ops-loading, .chunk-loading';

/** Measure the body independently so the shell can follow its natural height
 * while the fields and scroll region lay out normally. */
export function useCardHeight(card: RefObject<HTMLElement | null>, fitted: boolean): void {
	useLayoutEffect(() => {
		const shell = card.current;
		const content = shell?.querySelector<HTMLElement>(":scope > :is(.modal-body, .join-body)");
		const layer = shell?.closest("dialog");
		if (!fitted || shell == null || content == null) return;

		const style = getComputedStyle(shell);
		const time = style.getPropertyValue("--motion-open").trim();
		const duration = parseFloat(time) * (time.endsWith("ms") ? 1 : 1000);
		const easing = style.getPropertyValue("--ease-travel").trim();
		let natural: number | undefined;
		let motion: Animation | undefined;
		const observer = new ResizeObserver(([entry]) => {
			const bodyHeight = entry?.borderBoxSize[0]?.blockSize ?? content.offsetHeight;
			if (layer?.open === false || bodyHeight === 0) {
				natural = undefined;
				shell.style.removeProperty("--card-height");
				motion?.cancel();
				motion = undefined;
				return;
			}
			const next = bodyHeight + parseFloat(style.borderTopWidth) + parseFloat(style.borderBottomWidth) +
				parseFloat(style.paddingTop) + parseFloat(style.paddingBottom);
			const previous = natural;
			// One on its way holds the card at the height it had. What arrives
			// takes the card from there to its own.
			if (content.querySelector(PLACEHOLDER) != null && previous != null && next < previous) return;
			natural = next;
			shell.style.setProperty("--card-height", `${next}px`);
			if (previous === undefined || Math.abs(previous - next) < 1) return;
			const start = motion?.playState === "running" ? shell.offsetHeight : previous;
			motion?.cancel();
			motion = undefined;
			if (still() || hardlyShown(layer) || Math.abs(start - next) < 1) return;
			motion = shell.animate([{ height: `${start}px` }, { height: `${next}px` }], { duration, easing });
		});
		observer.observe(content, { box: "border-box" });
		// The join form moves between its steps itself.
		const settled = content.matches(".modal-body") ? watchParts(content) : undefined;
		return () => {
			settled?.();
			observer.disconnect();
			motion?.cancel();
		};
	}, [card, fitted]);
}
