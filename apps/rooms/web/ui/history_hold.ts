// Holds the browser's Back and Forward while the page asks about them.
//
// The browser moves first and tells the page after, so a held step has to be
// undone. The router can undo one itself, but takes the next step it hears of
// for that undoing. A second Back pressed before it lands then leaves the
// address on one room and the page on another. Here the steps are left to
// stop, and history goes back to the entry the page is on, counted from where
// it stopped.

/** How long no step has come before history is moved. */
const STILL_MS = 50;

export interface HeldPage {
	/** Whether the step the browser just took is one to ask about. */
	holds(): boolean;
	/** Ask, and call `step` to take the step after all. */
	ask(step: () => void): void;
	/** The page has moved, which leaves nothing for `step` to do. */
	recall(step: () => void): void;
}

/** Hold steps for `page`. Call it before the router is made: the window calls
 * its listeners in the order they came, and a held step has to stop here.
 * Returns what to call each time the page arrives at an entry. */
export function holdHistory(page: HeldPage): () => void {
	// The router numbers the entries it makes. An address edited in place makes
	// one without a number, which is given the next as the page arrives there.
	const entry = (): number | null => history.state?.idx ?? null;
	/** The entry the page is on, and the one the reader was going to. */
	let home = null as ReturnType<typeof entry>, target = home;
	/** Whether history stands off `home`, on its way back to it. */
	let away = false;
	/** Whether the reader said to go, and whether that step is under way. */
	let answered = false, going = false;
	let still: ReturnType<typeof setTimeout> | undefined;
	const move = (to: number | null) => history.go((to ?? 0) - (entry() ?? 0));
	const step = () => {
		answered = away;
		going = !away;
		if (going) move(target);
	};
	const popped = (event: Event) => {
		const at = entry();
		if (going || (!away && (at === null || home === null || !page.holds()))) {
			going = false;
			return;
		}
		event.stopImmediatePropagation();
		clearTimeout(still);
		const asked = away;
		away = at !== home;
		if (!away) {
			if (answered) step();
			return;
		}
		still = setTimeout(() => move(home), STILL_MS);
		// A step on top of one just asked about is the same one pressed again.
		if (asked) return;
		target = at;
		page.ask(step);
	};
	addEventListener("popstate", popped);
	return () => {
		// The address of the entry the page is on was put right. The page stands
		// where it did, and so does a question about leaving it.
		if (!going && !away && home !== null && entry() === home) return;
		clearTimeout(still);
		if (entry() === null) history.replaceState({ ...history.state, idx: (home ?? -1) + 1 }, "");
		home = entry();
		away = answered = false;
		going = false;
		page.recall(step);
	};
}
