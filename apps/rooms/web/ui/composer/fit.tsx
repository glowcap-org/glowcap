// How tall the message field is.
//
// CSS caps the field height. Refit the draft when the column rewraps it.

import { type RefObject, useCallback, useLayoutEffect, useRef } from "react";

export function useComposerFit(
	{ field, band, draft, enabled, placeholder }: {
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
	},
): void {
	const fit = useCallback(() => {
		const box = field.current;
		if (!box) return;
		// Measuring lets the field go to one row for a moment. The band keeps
		// its height through that, or the log above would be laid out taller
		// and a reader near its start moved.
		const around = band.current;
		if (around) around.style.minHeight = `${around.offsetHeight}px`;
		box.style.height = "auto";
		box.style.height = box.scrollHeight + "px";
		if (around) around.style.minHeight = "";
	}, [field, band]);

	// The placeholder is content too. A field that cannot be used carries the
	// reason as its placeholder, and those sentences are longer than any
	// addressee: left out of this list it is measured once, at whatever the
	// reason was when the field went quiet, and a later or longer one is cut off
	// inside a box still sized for the first.
	useLayoutEffect(fit, [draft, enabled, placeholder, fit]);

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
				fit();
			}
		});
		observer.observe(box);
		return () => observer.disconnect();
	}, [band, field, fit]);
}
