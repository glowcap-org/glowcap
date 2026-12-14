// The moves this page starts from script. A stylesheet answers a reader who
// asked for less motion through the rule in controls.css. That rule does not
// reach a move started here, so each caller asks `still` first.

let asked: MediaQueryList | undefined;

/** Whether this reader asked for less motion. */
export function lessMotion(): boolean {
	asked ??= globalThis.matchMedia?.("(prefers-reduced-motion: reduce)");
	return asked?.matches === true;
}

/** Whether a move started now would be unwanted or unseen: the reader asked
 * for less motion, or the page is out of sight. A page out of sight draws no
 * frames, so the moves started there would all begin when it comes back. */
export function still(): boolean {
	return lessMotion() || globalThis.document?.hidden === true;
}

/** Something already on the page going to where the page now puts it. */
export const TRAVEL = { duration: 200, easing: "cubic-bezier(.22, 1, .36, 1)" } as const;

/** The distance in pixels, about two lines of text, up to which a move keeps
 * the page's travel exactly. */
export const NEAR = 48;

/** Something already on the page going to where the page now puts it by
 * `distance`. A near move (within `NEAR`) takes the page's travel. A far move
 * takes longer and starts gently, so no frame carries more than a short step
 * of it and a reader follows it with the eye instead of seeing the page jump.
 * Its duration grows from the page's travel at `NEAR`, so it is continuous. */
export function pace(distance: number): { duration: number; easing: string } {
	const far = Math.abs(distance);
	if (far <= NEAR) return TRAVEL;
	return {
		duration: Math.min(420, TRAVEL.duration + (far - NEAR) * 1.2),
		easing: "cubic-bezier(.3, 0, .2, 1)",
	};
}

/** One new thing taking its place: a line, a mark, a menu. */
export const ARRIVAL = { duration: 160, easing: "ease-out" } as const;
export const OPEN = { duration: 240, easing: TRAVEL.easing } as const;

/** One new thing coming to its place among others that stand. */
export function arrive(what: Element, opacity = 0): Animation | undefined {
	if (!still()) return what.animate([{ opacity, translate: "0 var(--motion-rise)", offset: 0 }], ARRIVAL);
}

/** A whole part of the page being filled in. Nothing stands around it to
 * come in among, so it is shown and does not move. */
export function fillIn(what: Element, opacity = 0): Animation | undefined {
	if (!still()) return what.animate([{ opacity, offset: 0 }], ARRIVAL);
}
