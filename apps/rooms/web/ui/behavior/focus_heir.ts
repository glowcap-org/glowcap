// Where focus goes when a control leaves the page by succeeding: the last
// Load more, a field whose listener came up, a button its link replaced. Focus
// left on a removed node falls to the document (`focus.ts`), so the control
// names an heir.

import { type FocusEvent, useLayoutEffect, useRef } from "react";

/** Hands focus on when the control holding it leaves the page. Spread
 * `from(key)` on the control or what wraps it. When a commit of the calling
 * component takes that control away, focus goes to `heir(key)`. `each(keyOf)`
 * is for what wraps many controls: the key is read from the one taking focus. */
export function useFocusHeir<Key>(heir: (key: Key) => HTMLElement | null): {
	from(key: Key): { onFocus(): void; onBlur(event: FocusEvent): void };
	each(
		keyOf: (control: Element, container: Element) => Key,
	): { onFocus(event: FocusEvent): void; onBlur(event: FocusEvent): void };
} {
	const held = useRef<{ key: Key } | null>(null);
	useLayoutEffect(() => {
		const active = document.activeElement;
		if (held.current === null || (active !== null && active !== document.body)) return;
		const { key } = held.current;
		held.current = null;
		heir(key)?.focus();
	});
	// A control taken off the page is not one its reader left, and neither is
	// the control a reader keeps while they are in another window or tab.
	const onBlur = (event: FocusEvent) => {
		if (event.target.isConnected && document.activeElement !== event.target) held.current = null;
	};
	return {
		from: (key) => ({
			onFocus: () => {
				held.current = { key };
			},
			onBlur,
		}),
		each: (keyOf) => ({
			onFocus: (event) => {
				held.current = { key: keyOf(event.target, event.currentTarget) };
			},
			onBlur,
		}),
	};
}
