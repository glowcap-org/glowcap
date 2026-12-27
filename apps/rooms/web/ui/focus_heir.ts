// Where focus goes when a control leaves the page by succeeding: the last
// Load more, a field whose listener came up, a button its link replaced. Focus
// left on a removed node falls to the document (`focus.ts`), so the control
// names an heir.

import { type FocusEvent, useLayoutEffect, useRef } from "react";

/** Hands focus on when the control holding it leaves the page. Spread
 * `from(key)` on the control or what wraps it. When a commit of the calling
 * component takes that control away, focus goes to `heir(key)`. */
export function useFocusHeir<Key>(heir: (key: Key) => HTMLElement | null): {
	from(key: Key): { onFocus(): void; onBlur(event: FocusEvent): void };
} {
	const held = useRef<{ key: Key } | null>(null);
	useLayoutEffect(() => {
		const active = document.activeElement;
		if (held.current === null || (active !== null && active !== document.body)) return;
		const { key } = held.current;
		held.current = null;
		heir(key)?.focus();
	});
	return {
		from: (key) => ({
			onFocus: () => {
				held.current = { key };
			},
			// A control taken off the page is not one its reader left.
			onBlur: (event) => {
				if (event.target.isConnected) held.current = null;
			},
		}),
	};
}
