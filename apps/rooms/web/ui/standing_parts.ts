// How the parts of a surface make room when an answer changes one of them.
//
// Rooms asks for most things by message, so an answer lands a moment after the
// press and often changes how much room its part takes: a link's field comes
// where the button that made it was, or a question leaves with the thing it
// asked about. What stood goes to its new place, and what is new comes in
// among it, so a reader who looked away for the wait sees what changed.
//
// A surface asks for this. A message log, an agent's record, the operator's
// lists and the join steps move by rules of their own.

import { arrive, hardlyShown, OPEN, still } from "./motion.ts";

/** What moves as one: a surface's own children, a well's, the rows of a list
 * and what stands in one, and the controls of a row of them, which a progress
 * mark in one pushes along. */
const PARTS = [":scope", ".group", ".entries", ".entry", ".actions"].map((within) => `${within} > *`).join();

interface Place {
	readonly x: number;
	readonly y: number;
}

/** Where `part` is laid out in `root`, without the moves drawn over it. */
function placeIn(root: HTMLElement, part: HTMLElement): Place {
	let x = 0;
	let y = 0;
	for (let at: Element | null = part; at instanceof HTMLElement && at !== root; at = at.offsetParent) {
		// The surface is not always a box its parts are placed from.
		if (at.contains(root)) return { x: x - root.offsetLeft, y: y - root.offsetTop };
		x += at.offsetLeft;
		y += at.offsetTop;
	}
	return { x, y };
}

function placesIn(root: HTMLElement): Map<HTMLElement, Place> {
	const places = new Map<HTMLElement, Place>();
	for (const part of root.querySelectorAll<HTMLElement>(PARTS)) {
		if (part.offsetParent != null && !part.classList.contains("unseen")) places.set(part, placeIn(root, part));
	}
	return places;
}

/** Keep `root`'s parts moving to their places until the returned call. */
export function watchParts(root: HTMLElement): () => void {
	let stood = placesIn(root);
	const settle = () => {
		const was = stood;
		stood = placesIn(root);
		if (was.size === 0 || still() || hardlyShown(root.closest("dialog"))) return;
		const moved = new Map<HTMLElement, Place>();
		for (const [part, now] of stood) {
			const before = was.get(part);
			if (before == null) {
				// A part of something that is itself new comes in with it, and a
				// tab's panel is shown whole.
				const within = part.parentElement;
				const among = within === root || (within instanceof HTMLElement && was.has(within));
				if (among && part.role !== "tabpanel" && part.getAnimations().length === 0) arrive(part);
				continue;
			}
			const by = { x: before.x - now.x, y: before.y - now.y };
			moved.set(part, by);
			// A part inside one that moves is carried by it.
			let carrier = part.parentElement;
			while (carrier != null && carrier !== root && !moved.has(carrier)) carrier = carrier.parentElement;
			const carried = carrier == null ? undefined : moved.get(carrier);
			const x = by.x - (carried?.x ?? 0);
			const y = by.y - (carried?.y ?? 0);
			if (Math.abs(x) < 1 && Math.abs(y) < 1) continue;
			part.animate([{ transform: `translate(${x}px, ${y}px)` }, { transform: "none" }], {
				...OPEN,
				composite: "add",
			});
		}
	};
	const changes = new MutationObserver(settle);
	changes.observe(root, {
		attributeFilter: ["data-busy", "hidden"],
		characterData: true,
		childList: true,
		subtree: true,
	});
	// A window or a field that changes size moves parts under the reader's own
	// hand, so they go there at once.
	const size = new ResizeObserver(() => stood = placesIn(root));
	size.observe(root);
	return () => {
		changes.disconnect();
		size.disconnect();
	};
}

/** The surface to watch, for its `ref`. */
export const standingParts = (root: HTMLElement | null) => root == null ? undefined : watchParts(root);
