import { type RefObject, useLayoutEffect } from "react";
import { still } from "./motion.ts";

/** The scroll body lays out up to the viewport cap independently of the card.
 * The card can then follow loads, tab changes, and inline confirmation steps. */
export function useModalHeight(card: RefObject<HTMLElement | null>, fitted: boolean): void {
	useLayoutEffect(() => {
		const shell = card.current;
		const content = shell?.querySelector<HTMLElement>(":scope > .modal-body");
		const layer = shell?.closest("dialog");
		if (!fitted || shell == null || content == null || layer == null) return;

		const style = getComputedStyle(shell);
		const borders = parseFloat(style.borderTopWidth) + parseFloat(style.borderBottomWidth);
		const time = style.getPropertyValue("--motion-open").trim();
		const duration = parseFloat(time) * (time.endsWith("ms") ? 1 : 1000);
		const easing = style.getPropertyValue("--ease-travel").trim();
		let natural: number | undefined;
		let motion: Animation | undefined;
		const observer = new ResizeObserver(([entry]) => {
			const bodyHeight = entry?.borderBoxSize[0]?.blockSize ?? content.offsetHeight;
			if (!layer.open || bodyHeight === 0) {
				natural = undefined;
				return;
			}
			const next = bodyHeight + borders;
			const previous = natural;
			natural = next;
			if (previous === undefined || Math.abs(previous - next) < 1) return;
			const start = motion?.playState === "running" ? shell.offsetHeight : previous;
			motion?.cancel();
			motion = undefined;
			if (still() || Math.abs(start - next) < 1) return;
			motion = shell.animate([{ height: `${start}px` }, { height: `${next}px` }], { duration, easing });
		});
		observer.observe(content, { box: "border-box" });
		return () => {
			observer.disconnect();
			motion?.cancel();
		};
	}, [card, fitted]);
}
