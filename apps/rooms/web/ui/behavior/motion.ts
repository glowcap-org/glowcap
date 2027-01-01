// The moves this page starts from script. A stylesheet answers a reader who
// asked for less motion through the rule in controls.css. That rule does not
// reach a move started here, so each caller asks `still` first.

let asked: MediaQueryList | undefined;

/** Whether this reader asked for less motion. */
function lessMotion(): boolean {
	asked ??= globalThis.matchMedia?.("(prefers-reduced-motion: reduce)");
	return asked?.matches === true;
}

/** Whether a move started now would be unwanted or unseen: the reader asked
 * for less motion, or the page is out of sight. A page out of sight draws no
 * frames, so the moves started there would all begin when it comes back. */
export function still(): boolean {
	return lessMotion() || globalThis.document?.hidden === true;
}

/** Whether its reader can hardly see `layer` yet. An opening card only rises,
 * so what it holds takes its place and size at once. */
export function hardlyShown(layer: Element | null | undefined): boolean {
	return layer != null && Number(getComputedStyle(layer).opacity) < .5;
}

/** Something already on the page going to where the page now puts it. */
export const TRAVEL = { duration: 200, easing: "cubic-bezier(.22, 1, .36, 1)" } as const;

/** The distance in pixels, about two lines of text, up to which a move keeps
 * the page's travel exactly. */
export const NEAR_MOVE = 48;

/** What a far move adds to the page's travel for each pixel past `NEAR_MOVE`,
 * in milliseconds, and the longest a move takes. */
const PER_PIXEL = 1.2;
const LONGEST = 420;

/** Something already on the page going to where the page now puts it by
 * `distance`. A near move (within `NEAR_MOVE`) takes the page's travel. A far move
 * takes longer and starts gently, so a reader follows it with the eye. Its
 * duration grows from the page's travel at `NEAR_MOVE`, so it is continuous,
 * and stops at `LONGEST`: a move past a few hundred pixels is a fast glide. */
export function pace(distance: number): { duration: number; easing: string } {
	const far = Math.abs(distance);
	if (far <= NEAR_MOVE) return TRAVEL;
	return {
		duration: Math.min(LONGEST, TRAVEL.duration + (far - NEAR_MOVE) * PER_PIXEL),
		easing: "cubic-bezier(.3, 0, .2, 1)",
	};
}

/** How long a move takes and how it eases. */
export type Timing = ReturnType<typeof pace>;

/** Draw `what` `by` from where it stands, and let it travel there. */
export function move(what: Element, by: number, timing: Timing): Animation | undefined {
	if (Math.abs(by) < 1) return;
	return what.animate([{ transform: `translateY(${by}px)` }, { transform: "translateY(0)" }], {
		...timing,
		composite: "add",
	});
}

/** One new thing taking its place: a line, a mark, a menu. */
export const ARRIVAL = { duration: 160, easing: "ease-out" } as const;
export const OPEN = { duration: 240, easing: TRAVEL.easing } as const;

/** One new thing coming to its place among others that stand. */
export function arrive(what: Element): Animation | undefined {
	return still() ? undefined : what.animate([{ opacity: 0, translate: "0 var(--motion-rise)", offset: 0 }], ARRIVAL);
}

/** A whole part of the page being filled in. Nothing stands around it to
 * come in among, so it is shown and does not move. */
export function fillIn(what: Element, opacity = 0): Animation | undefined {
	return still() ? undefined : what.animate([{ opacity, offset: 0 }], ARRIVAL);
}
