// How the parts of a surface make room when an answer changes one of them.
//
// Rooms asks for most things by message, so an answer lands a moment after the
// press and often changes how much room its part takes: a link's field comes
// where the button that made it was, or a question leaves with the thing it
// asked about. What stood goes to its new place, and what is new comes in
// among it, so a reader who looked away for the wait sees what changed. A
// well draws its own edge, so it grows or closes to its new height with them,
// and a button whose label changes comes to its new width.
//
// A surface asks for this. A message log, an agent's record and the join steps
// move by rules of their own, and so do the rows of a list that is ticked
// (`MovingRows.tsx`). There this moves only the answers of a question, and only
// along their line. The head of that list keeps its place while the rows
// scroll, so a place it had before a scroll is not one it moves from.

import { arrive, hardlyShown, OPEN, still } from "./motion.ts";

/** What moves as one: a surface's own children, those of a tab, a form or a
 * section, a well's, the rows of a list and what stands in one, and the
 * controls of a row of them, which a progress mark in one pushes along. */
const PARTS =
	":is(:scope, [role=tabpanel], form, section, .group, .entries, .entry, .actions) > :not(.unseen, .moving-rows :not(.confirm > .actions > .button))";

interface Place {
	/** A button's right edge, because its width is drawn from there, and the
	 * left edge of any other part. */
	readonly x: number;
	readonly y: number;
	/** The height a well comes to, or the width a button does. While `resize`
	 * draws it on its way, a margin makes up what is left, so the two always
	 * add up to it. Any other part has 0. A button's label never wraps, so its
	 * height stays. */
	readonly size: number;
}

/** The way a part changes size: how large it is drawn, the style that draws
 * it, and the margin that makes up the rest. */
const ACROSS = ["offsetWidth", "width", "marginLeft"] as const;
const DOWN = ["offsetHeight", "height", "marginBottom"] as const;
const wayOf = (part: Element) => part.matches(".button") ? ACROSS : DOWN;

/** Draw a well or a button, which has no margin of its own, from `from` to
 * `to`. What is laid out around it stands at its new place from the start,
 * and only `watchParts` moves it. */
function resize(part: HTMLElement, from: number, to: number): Animation {
	const [, size, margin] = wayOf(part);
	return part.animate({
		[size]: [`${from}px`, `${to}px`],
		[margin]: [`${to - from}px`, "0px"],
		overflow: ["clip", "clip"],
		// A button's label stands where it will end while the ring comes in beside it.
		...(size === "width" && { justifyContent: ["end", "end"] }),
		// The box it stands in would stretch or squeeze it to its new size.
		flex: ["none", "none"],
	}, OPEN);
}

/** Where `part` is laid out in `root`, without the moves drawn over it. */
function placeIn(root: HTMLElement, part: HTMLElement): Omit<Place, "size"> {
	let x = 0;
	let y = 0;
	for (let at: Element | null = part; at instanceof HTMLElement && at !== root; at = at.offsetParent) {
		// The surface is not always a box its parts are placed from.
		if (at.contains(root)) return { x: x - root.offsetLeft, y: y - root.offsetTop };
		// An offset is counted from inside the border of the box it is placed in,
		// and a part that is moving is such a box to what it holds. The part's
		// own border adds the same to every place it is found at.
		x += at.offsetLeft + at.clientLeft;
		y += at.offsetTop + at.clientTop;
	}
	return { x, y };
}

function placesIn(root: HTMLElement): Map<HTMLElement, Place> {
	const places = new Map<HTMLElement, Place>();
	for (const part of root.querySelectorAll<HTMLElement>(PARTS)) {
		if (part.offsetParent == null) continue;
		const [drawn, , margin] = wayOf(part);
		const { x, y } = placeIn(root, part);
		places.set(part, {
			x: drawn === "offsetWidth" ? x + part[drawn] : x,
			y,
			size: part.matches(".well, .button") ? part[drawn] + parseFloat(getComputedStyle(part)[margin]) : 0,
		});
	}
	return places;
}

/** Keep `root`'s parts moving to their places until the returned call. */
export function watchParts(root: HTMLElement): () => void {
	let stood = placesIn(root);
	const resizing = new Map<HTMLElement, Animation>();
	const settle = () => {
		const was = stood;
		// One changed again on its way goes on from the size it is drawn at, and
		// stops there first, because its motion hides the size it now has.
		const drawn = new Map<HTMLElement, number>();
		for (const [part, motion] of resizing) {
			if (motion.playState === "running") drawn.set(part, part[wayOf(part)[0]]);
		}
		// Cancelling changes layout. Read every in-flight size from the same
		// frame before releasing any of them.
		for (const motion of resizing.values()) motion.cancel();
		resizing.clear();
		stood = placesIn(root);
		if (was.size === 0 || still() || hardlyShown(root.closest("dialog"))) return;
		const arrivals: HTMLElement[] = [];
		const moved = new Map<Element | null, Omit<Place, "size">>();
		for (const [part, now] of stood) {
			const before = was.get(part);
			if (before == null) {
				// A part of something that is itself new comes in with it, and a
				// tab's panel is shown whole.
				const within = part.parentElement;
				if (
					within != null && (within === root || was.has(within)) && part.role !== "tabpanel"
				) arrivals.push(part);
				continue;
			}
			const from = drawn.get(part) ?? before.size;
			if (Math.abs(from - now.size) >= 1) resizing.set(part, resize(part, from, now.size));
			const by = { x: before.x - now.x, y: before.y - now.y };
			moved.set(part, by);
			// A part inside one that moves is carried by it.
			let carrier = part.parentElement;
			while (carrier != null && !moved.has(carrier)) carrier = carrier.parentElement;
			const carried = moved.get(carrier);
			const x = by.x - (carried?.x ?? 0);
			const y = part.closest(".tick-bar, .moving-rows") ? 0 : by.y - (carried?.y ?? 0);
			if (Math.abs(x) < 1 && Math.abs(y) < 1) continue;
			part.animate([{ transform: `translate(${x}px, ${y}px)` }, { transform: "none" }], {
				...OPEN,
				composite: "add",
			});
		}
		// Read the whole batch before any arrival invalidates style again.
		const fresh = arrivals.filter((part) => part.getAnimations().length === 0);
		for (const part of fresh) arrive(part);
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
	const size = new ResizeObserver((entries) => {
		for (const { target } of entries) {
			if (!root.contains(target)) size.unobserve(target);
		}
		stood = placesIn(root);
	});
	size.observe(root);
	// A disclosure can grow inside a full scroller without resizing it. Follow
	// its CSS motion so the next answer never replays the whole expansion.
	const toggle = (event: Event) => {
		if (event.target instanceof HTMLDetailsElement) size.observe(event.target);
	};
	root.addEventListener("toggle", toggle, true);
	return () => {
		root.removeEventListener("toggle", toggle, true);
		changes.disconnect();
		size.disconnect();
	};
}

/** The surface to watch, for its `ref`. */
export const standingParts = (root: HTMLElement | null) => root == null ? undefined : watchParts(root);
