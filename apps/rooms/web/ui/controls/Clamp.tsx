// Text held to its lines, with the rest one step away. Every place that
// cuts text a reader may want whole cuts it by these rules, so a cut always
// shows that it happened and how to see the rest:
//
// - A one-line label, such as a card's or a dialog's name, a chip's words, or
//   a file, ends in the ellipsis, and its whole text is one step away: the
//   view the label opens, the text under it, and its title under a pointer
//   (`ClampLabel`).
// - Held in place: text of more than one line, such as an exact command or a
//   refusal, ends at its last line in the ellipsis and the page's word,
//   `More`, in the line itself where the cut is. The word is the control, so
//   the text around it can be selected, and a tap on the text presses it too. It shows the rest where it stands,
//   with `Less` to take it back (`Clamp`, `Said`). Shown whole past
//   its place's bound, the text scrolls inside that bound, and the edge with
//   more beyond it fades. A place that can grow shows the text whole from the
//   start and needs no word (`ClampOpen`).
// - Folded in a list: a row whose name is cut ends in the fold's chevron, so a
//   long list is not a column of words, and opening the row shows its name
//   whole (a step's row).
// - Opened elsewhere: a card or chip that opens its object's own view ends in
//   the opener's chevron, and its ellipsis needs no word of its own, because
//   the whole control opens the view where the text stands whole (a live
//   card, `LiveChip`).
//
// Text can be cut twice: by the place it stands in, and before it reached the
// page, as a producer bounds a title and keeps the exact words elsewhere.
// Such text ends in the ellipsis even where it fits, and where nothing on the
// page holds its rest, the line under it says so (`ClampRest`). The page
// never guesses a second cut: whoever draws the text knows it, and says so
// with `cut`.
//
// The cut is measured on the element, never guessed from length, so text
// that fits is plain text and no control opens onto nothing more. The lines
// are the place's to choose: one unless its rule sets `--clamp-lines`.

import { type MouseEvent, type ReactNode, type RefObject, useCallback, useLayoutEffect, useRef, useState } from "react";
import { classNames } from "./classes.ts";
import { clampEllipsis, clampLess, clampMore } from "../../../lib/text/controls.ts";

// One delivery for all labels whose boxes changed together. The ref that
// attaches a label also removes it when the control or its text is replaced.
const measurements = new WeakMap<Element, () => void>();
let sizes: ResizeObserver | undefined;
function observeSize(node: HTMLElement, measure: () => void) {
	sizes ??= new ResizeObserver((entries) => {
		for (const entry of entries) measurements.get(entry.target)?.();
	});
	measurements.set(node, measure);
	sizes.observe(node);
}

/** Whether the held text is being cut, measured on the element itself and
 * again whenever its content or box width changes. A node with no layout, the card it
 * sits on is closed under another layer, says nothing, so the answer it gave
 * while visible stands: flipping to "not cut" there would swap the control
 * for plain text and lose the focus a closing layer returns to it. The same
 * holds while the text is shown `whole`, when nothing cuts it to measure and
 * the element only says whether it scrolls (`data-scrolls`). */
export function useClamped(
	content: ReactNode,
	whole = false,
): { ref: (node: HTMLElement | null) => void; clamped: boolean; element: RefObject<HTMLElement | null> } {
	const [clamped, setClamped] = useState(false);
	const element = useRef<HTMLElement | null>(null);
	const measure = useCallback(() => {
		const current = element.current;
		if (current === null || current.clientHeight === 0) return;
		// Shown whole, nothing cuts the text to measure, but it may scroll
		// inside its place's bound, and only then does it draw a fading edge.
		current.toggleAttribute("data-scrolls", whole && current.scrollHeight > current.clientHeight + 1);
		if (whole) return;
		setClamped(
			current.scrollHeight > current.clientHeight + 1 || current.scrollWidth > current.clientWidth + 1,
		);
	}, [whole]);
	const ref = useCallback((node: HTMLElement | null) => {
		if (element.current != null) {
			sizes?.unobserve(element.current);
			measurements.delete(element.current);
		}
		element.current = node;
		if (node == null || typeof ResizeObserver === "undefined") return;
		observeSize(node, measure);
	}, [measure]);
	// Content can change without a resize. Read the current node before paint.
	useLayoutEffect(measure, [content, measure]);
	return { ref, clamped, element };
}

/** Text shown whole from the start, in a place that grows to hold it. Past
 * the place's bound it scrolls. */
export function ClampOpen({ className, children }: { className?: string; children: string }) {
	const { ref } = useClamped(children, true);
	return <span ref={ref} className={classNames("clamp", className)} data-whole="">{children}</span>;
}

/** Text held to its lines, with the rest a press away where it stands. Other
 * text in the same place starts held again. */
export function Clamp({ className, children }: { className?: string; children: string }) {
	const [shown, setShown] = useState<string | null>(null);
	const whole = shown === children;
	const { ref, clamped } = useClamped(children, whole);
	if (!clamped) return <span ref={ref} className={classNames("clamp", className)}>{children}</span>;
	const word = whole ? clampLess : clampMore;
	// A tap never selects text, so by touch all of the held text is the target.
	const tapped = (event: MouseEvent<HTMLElement>) => {
		if ("pointerType" in event.nativeEvent && event.nativeEvent.pointerType === "touch") setShown(children);
	};
	return (
		<span className="clamp-held" onClick={whole ? undefined : tapped}>
			<span ref={ref} className={classNames("clamp", className)} data-whole={whole ? "" : undefined}>
				{
					/* The word floats to the end of the last line, so it stands in the text where the cut is.
			    It precedes the text to float there, so its words are drawn from `data-word` and stay
			    out of the text a reader copies or a proof reads. */
				}
				<span className="clamp-tail">
					{!whole && <span className="clamp-dots" data-word={clampEllipsis} aria-hidden="true" />}
					<button
						type="button"
						className="clamp-more"
						aria-expanded={whole}
						aria-label={word}
						onClick={() => setShown(whole ? null : children)}
					>
						<span className="clamp-show" data-word={word} aria-hidden="true" />
					</button>
				</span>
				{children}
			</span>
		</span>
	);
}

/** A one-line label: a name, a chip's words, a file, a command. Cut, it ends
 * in the ellipsis, and its whole text, read from what it draws, is its title.
 * `cut` says the text was cut before it reached the page, so it ends in the
 * ellipsis even where it fits. */
export function ClampLabel(
	{ as: Tag = "span", className, cut = false, children }: {
		as?: "span" | "strong";
		className: string;
		cut?: boolean;
		children: ReactNode;
	},
) {
	const { ref, clamped, element } = useClamped(children);
	useLayoutEffect(() => {
		const node = element.current;
		if (node == null) return;
		if (clamped) node.setAttribute("title", node.textContent ?? "");
		else node.removeAttribute("title");
	}, [clamped, children, element]);
	return <Tag ref={ref} className={className} data-cut={cut ? "" : undefined}>{children}</Tag>;
}

/** The line under a text cut twice that says where its rest is, or that
 * nothing on the page holds it. */
export function ClampRest({ children }: { children: ReactNode }) {
	return <span className="clamp-rest">{children}</span>;
}
