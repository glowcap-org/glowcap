// A part of a live object that says something new is filled in, as a line's
// step is when the step is another and a log row's changed part is when it
// reads differently. It is shown in place and does not move.
import { type RefObject, useLayoutEffect, useRef } from "react";
import { fillIn } from "../behavior/motion.ts";

/** Where the part is drawn, filled in each time `said` changes after it is
 * first drawn. A change that comes while the one before is still being filled
 * in only takes its place, so changes that come quickly do not flicker. */
export function useFilledIn<E extends Element>(said: unknown, opacity = 0): RefObject<E | null> {
	const drawn = useRef<E>(null);
	const shown = useRef(said);
	useLayoutEffect(() => {
		const changed = shown.current !== said;
		shown.current = said;
		if (changed && drawn.current != null && drawn.current.getAnimations().length === 0) {
			fillIn(drawn.current, opacity);
		}
	}, [said, opacity]);
	return drawn;
}
