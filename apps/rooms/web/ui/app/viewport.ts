import { useLayoutEffect } from "react";

export function useVisualViewport() {
	// Safari pans and shrinks the visible area for the keyboard while leaving
	// the layout viewport intact. Ignore temporary zoom while measuring.
	useLayoutEffect(() => {
		const view = globalThis.visualViewport;
		if (!view) return;
		const style = document.documentElement.style;
		let frame = 0;
		const fit = () => {
			frame = 0;
			if (view.scale !== 1 || view.height <= 0) return;
			style.setProperty("--view-height", view.height + "px");
			style.setProperty("--view-top", Math.max(0, view.offsetTop) + "px");
		};
		const schedule = () => {
			frame ||= requestAnimationFrame(fit);
		};
		fit();
		view.addEventListener("resize", schedule);
		view.addEventListener("scroll", schedule);
		return () => {
			view.removeEventListener("resize", schedule);
			view.removeEventListener("scroll", schedule);
			cancelAnimationFrame(frame);
			style.removeProperty("--view-height");
			style.removeProperty("--view-top");
		};
	}, []);
}
