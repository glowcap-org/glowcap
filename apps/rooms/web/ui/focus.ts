// Where focus goes when a question leaves the page.
//
// A question that is answered goes, and often its row goes with it. Focus
// left on a removed node falls to the document, and a keyboard or screen
// reader user starts again from the top. Focus goes back to the control that
// asked. When that control left, it goes to its row, then to the row beside
// it, so a reader taking several rows away stays where they were working, and
// last to the title over the list.

export interface FocusHome {
	readonly opener: Element | null;
	readonly row: Element | null;
	readonly beside: Element | null;
	readonly title: HTMLElement | null;
}

/** Call while the opener still holds focus. */
export function focusHomeOf(opener: Element | null): FocusHome {
	const before = opener?.closest(".well")?.previousElementSibling;
	const title = before?.matches(".well-title")
		? before
		: (before ?? opener?.closest("section"))?.querySelector(".well-title");
	// A browser that leaves a pressed button unfocused reports the document.
	if (opener === document.body) opener = null;
	const row = opener?.closest("li") ?? null;
	const beside = row?.nextElementSibling ?? row?.previousElementSibling ?? null;
	return { opener, row, beside, title: title instanceof HTMLElement ? title : null };
}

/** Focus is nowhere the reader put it: on the document, or parked on a title
 * here. An answer that arrives then may take it. */
export function focusUnplaced(): boolean {
	const active = document.activeElement;
	return active === null || active === document.body || active.matches(".well-title");
}

/** The first control in `row` that takes a press. */
function controlIn(row: Element | null): Element | null {
	return row?.isConnected ? row.querySelector("button:not(:disabled), a[href]") : null;
}

/** Whether `target` took focus. */
function lands(target: Element | null | undefined): boolean {
	if (!(target instanceof HTMLElement) || !target.isConnected || target.matches(":disabled")) return false;
	target.focus();
	return document.activeElement === target;
}

/** Puts focus back after the question that held it left, and says whether it
 * is placed. A reader who `declined` goes back to the control that asked,
 * over wherever its site parked focus as the question left. Any other ending
 * leaves focus its site placed, and takes focus left on the document to that
 * control, its row, the row beside it, then the title. */
export function returnFocus({ opener, row, beside, title }: FocusHome, declined: boolean): boolean {
	const active = document.activeElement;
	const placed = active !== null && active !== document.body;
	const asked = opener?.isConnected ? opener : opener?.id ? document.getElementById(opener.id) : null;
	if ((declined || !placed) && lands(asked)) return true;
	return placed || [controlIn(row), controlIn(beside), title].some((target) => lands(target));
}
