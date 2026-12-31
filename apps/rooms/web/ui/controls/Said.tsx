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
// A field keeps this region mounted so a refusal can be announced as it lands.
// An empty region stays available for announcements without reserving space.
//
// A short one is the whole of it. A long one is held to two lines, and the
// rest opens where it stands, as every held text on the page does
// (`Clamp.tsx`).
//
// Words that report an error are words a reader takes elsewhere, to a search
// or to whoever runs the server, so a copy control stands at the end of their
// first line. It copies all of them, held or whole.

import type { ElementType, ReactNode } from "react";
import { classNames } from "./classes.ts";
import { Clamp } from "./Clamp.tsx";
import { CopyButton } from "./Copy.tsx";
import { Icon } from "./icons.tsx";
import { useTextArrival } from "../behavior/text_arrival.ts";
import { copyError } from "../../../lib/text/controls.ts";

/** Failure stays with a field that would not take the value. Warning stays with
 * a control whose standing condition the reader can still act on. Success says
 * an act went through, where its button is. */
type SaidKind = "failure" | "warning" | "success";

export function Said(
	{ kind, id, as: Tag = "p", className, announced = true, copies = kind === "failure", children }: {
		kind: SaidKind;
		id?: string;
		as?: ElementType;
		className?: string;
		/** False inside a region that already announces what it holds. */
		announced?: boolean;
		/** Whether the words report an error, so they can be copied. A failure
		 * always does. A warning says so when it carries one. */
		copies?: boolean;
		children?: ReactNode;
	},
) {
	const empty = children == null || children === "";
	const said = classNames("said", className);
	const error = copies && !empty && typeof children === "string" ? children : null;
	const role = !announced ? undefined : kind === "success" ? "status" : "alert";
	const row = useTextArrival<HTMLElement>(children, true);
	return (
		<Tag id={id} className={said} data-kind={kind} data-copies={error != null || undefined} role={role} ref={row}>
			{!empty && kind === "success" && <Icon name="check" size={14} />}
			{empty
				? ""
				: typeof children === "string" && kind !== "success"
				? <Clamp className="said-clamp">{children}</Clamp>
				: children}
			{error != null && (
				<CopyButton className="said-copy" text={error} label={copyError} size="small" variant="ghost" />
			)}
		</Tag>
	);
}
