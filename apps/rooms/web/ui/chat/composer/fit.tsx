// How tall the message field is.
//
// Let the browser size a draft in one pass where it can. WebKit can
// leave a wrapped placeholder short of its last line, so measure empty
// fields and refit them when the column changes width.

import { type RefObject, useCallback, useLayoutEffect, useRef } from "react";

const fitsContent = globalThis.CSS?.supports("field-sizing", "content");

function fitField(
	field: RefObject<HTMLTextAreaElement | null>,
	band: RefObject<HTMLDivElement | null>,
	cssFitsDraft: boolean,
) {
	const box = field.current;
	if (!box) return;
	if (cssFitsDraft) {
		box.style.height = "";
		return;
	}
	// Measuring lets the field go to one row for a moment. The band keeps
	// its height through that, or the log above would be laid out taller
	// and a reader near its start moved.
	const around = band.current;
	if (around) around.style.minHeight = `${around.offsetHeight}px`;
	box.style.height = "auto";
	box.style.height = box.scrollHeight + "px";
	if (around) around.style.minHeight = "";
}

export function useComposerFit(
	{ field, band, draft, placeholder }: {
		/** The message box being fitted. */
		field: RefObject<HTMLTextAreaElement | null>;
		/** The band it sits in. */
		band: RefObject<HTMLDivElement | null>;
		/** What the box is showing: the draft when there is one, the placeholder
		 * when there is not. Each is a separate reason for the box to need a
		 * different height. */
		draft: string;
		placeholder: string;
	},
): void {
	const cssFitsDraft = fitsContent && draft !== "";
	const fit = useCallback(() => fitField(field, band, cssFitsDraft), [field, band, cssFitsDraft]);

	// The placeholder is content too: a longer addressee wraps onto more lines.
	const measured = cssFitsDraft ? null : draft;
	useLayoutEffect(fit, [measured, placeholder, fit]);

	const fitted = useRef(0);
	useLayoutEffect(() => {
		if (cssFitsDraft) return;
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
	}, [band, fit, cssFitsDraft]);
}
