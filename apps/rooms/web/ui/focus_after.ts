// Where focus goes when a button's own answer takes the button away.

import { type RefObject, useLayoutEffect, useRef } from "react";
import { focusUnplaced } from "./focus.ts";

/** A ref for a button that leaves once its act succeeds. Focus still on it
 * then goes to the control named `next`, which stays. */
export function useFocusAfter(next: string | undefined): RefObject<HTMLButtonElement | null> {
	const ref = useRef<HTMLButtonElement>(null);
	useLayoutEffect(() => {
		const button = ref.current;
		if (button == null || next == null) return;
		return () => {
			if (document.activeElement !== button) return;
			requestAnimationFrame(() => {
				if (focusUnplaced()) document.getElementById(next)?.focus();
			});
		};
	}, [next]);
	return ref;
}
