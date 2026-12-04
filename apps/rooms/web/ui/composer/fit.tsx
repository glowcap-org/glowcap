// How tall the message field is.
//
// The field grows with its draft up to the stylesheet's cap. The band's width
// is what re-wraps the field, so the band is watched here too, and a band
// that changes height tells whoever keeps the newest line in view.

import { type RefObject, useCallback, useLayoutEffect, useRef } from "react";

export function useComposerFit(
	{ field, band, draft, enabled, placeholder, onResize }: {
		/** The message box being fitted. */
		field: RefObject<HTMLTextAreaElement | null>;
		/** The band it sits in. */
		band: RefObject<HTMLDivElement | null>;
		/** What the box is showing: the draft when there is one, the placeholder
		 * when there is not, and whether it can be used at all. Each is a
		 * separate reason for the box to need a different height. */
		draft: string;
		enabled: boolean;
		placeholder: string;
		/** Run whenever the band changes size, so the newest line can be kept
		 * clear of a band that grew over it. */
		onResize: () => void;
	},
): void {
	// The cap is the stylesheet's `max-height`, read rather than repeated: two
	// copies of one number drift the moment either moves. It is read when the
	// band first has a width and whenever that width changes, which is when a
	// media query could have moved it, and remembered between, because asking
	// for it is a style recalculation and asking on every character is one per
	// keystroke. The band's first answer comes before the first paint, so the
	// first fit, made before the cap is known, is never drawn.
	const cap = useRef(Infinity);
	const fit = useCallback(() => {
		const box = field.current;
		if (!box) return;
		box.style.height = "auto";
		box.style.height = Math.min(box.scrollHeight, cap.current) + "px";
	}, [field]);

	// The placeholder is content too. A field that cannot be used carries the
	// reason as its placeholder, and those sentences are longer than any
	// addressee: left out of this list it is measured once, at whatever the
	// reason was when the field went quiet, and a later or longer one is cut off
	// inside a box still sized for the first.
	useLayoutEffect(fit, [draft, enabled, placeholder, fit]);

	// The band stands below the scroll region it serves, so a band that grows
	// shortens the region from its end and covers the newest line until the
	// region scrolls to its new end.
	const fitted = useRef(0);
	useLayoutEffect(() => {
		const box = band.current;
		if (box === null) return;
		const observer = new ResizeObserver(() => {
			const width = box.getBoundingClientRect().width;
			// A narrower column re-wraps what the field already holds, and the
			// height fitted before the resize does not cover it: the last line a
			// reader needs is the one cut in half. Width alone is the trigger,
			// because fitting changes the band's height and answering that would
			// call this again.
			if (width !== fitted.current) {
				fitted.current = width;
				const area = field.current;
				if (area) cap.current = parseFloat(getComputedStyle(area).maxHeight) || Infinity;
				fit();
			}
			onResize();
		});
		observer.observe(box);
		return () => observer.disconnect();
	}, [band, field, fit, onResize]);
}
