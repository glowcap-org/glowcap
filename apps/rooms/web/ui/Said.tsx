// A reply that still belongs to the control it answers: a refusal, a warning
// that stands, or the word that an act went through.
//
// Toasts leave. These stay with the field, the bell, the meter, or the button
// they describe, on a line of their own. Over a form control, because the
// reader has to act on it before the answer will be taken. Under a bell, a
// meter, or an act, which have no answer to correct. A refusal arriving over a
// field moves the field down as it lands. That is the price of keeping it out
// from behind a phone's keyboard. Refusal is danger ink, a standing
// condition is warning ink, and success is teal with a check, the three inks
// the page's notices already use, so a reader who has seen one knows this.
//
// Render one only when there is something to say. An empty one shows nothing,
// but it is still a child of whatever holds it: it takes its share of a flex
// parent's gap, and it takes real height from any rule that reserves it a line.
// A reply nobody made is worth neither.
//
// The composer's availability line is the one exception, and it pays for itself
// by hand: it stays mounted while empty so the row beneath the field always has
// it to compare against and to measure, and `composer.css` drops every child of
// that row that has nothing in it, so an empty one costs no width and no gap.
// An exception that did not do that would sit in the row as a blank holding its
// place, which is the thing this paragraph is about.
//
// A short one is the whole of it. A long one is held to two lines, and the
// rest opens where it stands, as every held text on the page does
// (`Clamp.tsx`).

import type { ElementType, ReactNode } from "react";
import { classNames } from "./classes.ts";
import { Clamp } from "./Clamp.tsx";
import { Icon } from "./icons.tsx";

/** Failure stays with a field that would not take the value. Warning stays with
 * a control whose standing condition the reader can still act on. Success says
 * an act went through, where its button is. */
type SaidKind = "failure" | "warning" | "success";

export function Said(
	{ kind, id, as: Tag = "p", className, children }: {
		kind: SaidKind;
		id?: string;
		as?: ElementType;
		className?: string;
		children?: ReactNode;
	},
) {
	const empty = children == null || children === "";
	const said = classNames("said", className);
	const role = empty ? undefined : kind === "success" ? "status" : "alert";
	if (typeof children === "string" && !empty && kind !== "success") {
		return (
			<Tag id={id} className={said} data-kind={kind} role={role}>
				<Clamp className="said-clamp">{children}</Clamp>
			</Tag>
		);
	}
	return (
		<Tag id={id} className={said} data-kind={kind} role={role}>
			{!empty && kind === "success" && <Icon name="check" size={14} />}
			{empty ? "" : children}
		</Tag>
	);
}
