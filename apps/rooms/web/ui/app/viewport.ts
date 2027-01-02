import { useLayoutEffect } from "react";

export function useVisualViewport() {
	// Safari pans and shrinks the visible area for the keyboard while leaving
	// the layout viewport intact. Ignore temporary zoom while measuring.
	useLayoutEffect(() => {
		const view = globalThis.visualViewport;
		if (!view) return;
		// A keyboard transition can change both bounds every frame. Give them
		// directly to the boxes that use them, including ones mounted mid-pan.
		// Inheriting from the root restyles every message on every step.
		const sheet = new CSSStyleSheet();
		sheet.replaceSync(`
			.app, .modal, .modal-card, .composer textarea, .composer-files {}
			@property --view-height { syntax: "*"; inherits: false; }
			@property --view-top { syntax: "*"; inherits: false; }
		`);
		document.adoptedStyleSheets.push(sheet);
		const boxes = (sheet.cssRules[0] as CSSStyleRule).style;
		// Open menus observe the fitted bounds on the root to place their layer.
		const bounds = document.documentElement.dataset;
		let frame = 0;
		const fit = () => {
			frame = 0;
			if (view.scale !== 1 || view.height <= 0) return;
			const height = String(view.height);
			const top = String(Math.max(0, view.offsetTop));
			if (bounds.viewHeight !== height) {
				boxes.setProperty("--view-height", height + "px");
				bounds.viewHeight = height;
			}
			if (bounds.viewTop !== top) {
				boxes.setProperty("--view-top", top + "px");
				bounds.viewTop = top;
			}
		};
		const schedule = () => {
			if (!frame) frame = requestAnimationFrame(fit);
		};
		fit();
		view.addEventListener("resize", schedule);
		view.addEventListener("scroll", schedule);
		return () => {
			view.removeEventListener("resize", schedule);
			view.removeEventListener("scroll", schedule);
			cancelAnimationFrame(frame);
			document.adoptedStyleSheets = document.adoptedStyleSheets.filter((item) => item !== sheet);
			delete bounds.viewHeight;
			delete bounds.viewTop;
		};
	}, []);
}
