// How the parts of a surface make room when an answer changes one of them.
//
// Rooms asks for most things by message, so an answer lands a moment after the
// press and often changes how much room its part takes: a link's field comes
// where the button that made it was, or a question leaves with the thing it
// asked about. What stood goes to its new place, and what is new comes in
// among it, so a reader who looked away for the wait sees what changed. A
// well draws its own edge, so it grows or closes to its new height with them.
//
// A surface asks for this. A message log, an agent's record and the join steps
// move by rules of their own, and so do the rows of an operator's list
// (`OperatorRow.tsx`), which this leaves alone.

import { arrive, hardlyShown, OPEN, still } from "./motion.ts";

/** What moves as one: a surface's own children, those of a tab, a form or a
 * section, a well's, the rows of a list and what stands in one, and the
 * controls of a row of them, which a progress mark in one pushes along. */
const PARTS =
	":is(:scope, [role=tabpanel], form, section, .group, .entries, .entry, .actions) > :not(.unseen, .ops-rows *)";

interface Place {
	readonly x: number;
	readonly y: number;
	/** The height a well comes to. While `resize` draws it on its way, the
	 * margin under it makes up what is left, so the two always add up to it.
	 * Any other part has 0. */
	readonly room: number;
}

/** Draw `well`, which has no margin of its own, from `from` to `to` high. What
 * is laid out around it stands at its new place from the start, and only
 * `watchParts` moves it. */
function resize(well: HTMLElement, from: number, to: number): Animation {
	return well.animate({
		height: [`${from}px`, `${to}px`],
		marginBlockEnd: [`${to - from}px`, "0px"],
		overflow: ["clip", "clip"],
		// A card that scrolls would squeeze it to what it now holds.
		flexShrink: [0, 0],
	}, OPEN);
}

/** Where `part` is laid out in `root`, without the moves drawn over it. */
function placeIn(root: HTMLElement, part: HTMLElement): Omit<Place, "room"> {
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
		const room = part.classList.contains("well")
			? part.offsetHeight + parseFloat(getComputedStyle(part).marginBlockEnd)
			: 0;
		places.set(part, { ...placeIn(root, part), room });
	}
	return places;
}

/** Keep `root`'s parts moving to their places until the returned call. */
export function watchParts(root: HTMLElement): () => void {
	let stood = placesIn(root);
	const resizing = new Map<HTMLElement, Animation>();
	const settle = () => {
		const was = stood;
		// A well changed again on its way goes on from the height it is drawn at,
		// and stops there first, because its motion hides the height it now has.
		const drawn = new Map<HTMLElement, number>();
		for (const [well, motion] of resizing) {
			if (motion.playState === "running") drawn.set(well, well.offsetHeight);
			motion.cancel();
		}
		resizing.clear();
		stood = placesIn(root);
		if (was.size === 0 || still() || hardlyShown(root.closest("dialog"))) return;
		const moved = new Map<Element | null, Omit<Place, "room">>();
		for (const [part, now] of stood) {
			const before = was.get(part);
			if (before == null) {
				// A part of something that is itself new comes in with it, and a
				// tab's panel is shown whole.
				const within = part.parentElement;
				if (
					(within === root || (within != null && was.has(within))) && part.role !== "tabpanel" &&
					part.getAnimations().length === 0
				) arrive(part);
				continue;
			}
			const from = drawn.get(part) ?? before.room;
			if (Math.abs(from - now.room) >= 1) resizing.set(part, resize(part, from, now.room));
			const by = { x: before.x - now.x, y: before.y - now.y };
			moved.set(part, by);
			// A part inside one that moves is carried by it.
			let carrier = part.parentElement;
			while (carrier != null && carrier !== root && !moved.has(carrier)) carrier = carrier.parentElement;
			const carried = moved.get(carrier);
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
