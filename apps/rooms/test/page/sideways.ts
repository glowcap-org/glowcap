// A page scrolls down and never sideways. One that slides sideways by even a
// pixel moves under a finger on its way down.

import type { Page } from "playwright";

/** What makes a page under `root` slide sideways, or stands past its edge where
 * nothing can scroll to it. A region that scrolls only sideways, as a table or
 * a line of code does, is meant to, and so is a terminal, whose lines never wrap. */
export function sidewaysReach(tab: Page, root: string): Promise<string[]> {
	return tab.evaluate((root) => {
		const scope = document.querySelector(root);
		if (scope == null) return [`no ${root} on the page`];
		const name = (el: Element) =>
			`${el.tagName.toLowerCase()}${el.id && `#${el.id}`}.${[...el.classList].join(".")}`;
		const found: string[] = [];
		for (const page of [scope, ...scope.querySelectorAll("*")]) {
			const { overflowX, overflowY } = getComputedStyle(page);
			if (overflowY !== "auto" && overflowY !== "scroll" || page.clientWidth === 0) continue;
			if (page.matches(":has(> .record-body > .live-terminal)")) continue;
			if (overflowX !== "hidden" && page.scrollWidth > page.clientWidth) {
				found.push(`${name(page)} slides ${page.scrollWidth - page.clientWidth}px sideways`);
			}
			const left = page.getBoundingClientRect().left + page.clientLeft;
			const right = left + page.clientWidth;
			for (const part of page.querySelectorAll("*")) {
				const box = part.getBoundingClientRect();
				const past = Math.max(box.right - right, left - box.left);
				if (past <= 0.5 || !part.checkVisibility()) continue;
				let clipped = part.parentElement;
				while (clipped !== page && clipped != null && getComputedStyle(clipped).overflowX === "visible") {
					clipped = clipped.parentElement;
				}
				if (clipped === page || clipped?.matches(".ops-page-body")) {
					found.push(`${name(part)} stands ${Math.ceil(past)}px past the edge of ${name(page)}`);
				}
			}
		}
		return found;
	}, root);
}
