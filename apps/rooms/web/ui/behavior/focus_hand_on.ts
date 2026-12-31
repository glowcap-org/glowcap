// Where the keyboard goes when the control that holds it leaves the page.
import { type RefObject, useLayoutEffect } from "react";

/** Moves the keyboard on to `heir` when the control in `held` goes, or stops
 * `standing`, with the keyboard on it. */
export function useFocusHandOn(
	held: RefObject<HTMLElement | null>,
	heir: RefObject<HTMLElement | null>,
	standing = true,
): void {
	useLayoutEffect(() => {
		if (!standing) return;
		const element = held.current;
		return () => {
			if (element == null || document.activeElement !== element) return;
			// oxlint-disable-next-line react/exhaustive-deps -- the heir is whatever stands there as this one goes
			heir.current?.focus({ preventScroll: true });
		};
	}, [held, heir, standing]);
}
