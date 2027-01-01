// A failure with a way forward: what happened, what to do about it, and the
// acts that do it, held together by one rule at the left in the tone of what
// happened. A question that stands in a row wears the same rule (`Confirm`).
//
// `Said` alone is for a reason whose control is already beside it, such as a
// field's. This is for one that brings its own act.

import type { ReactNode } from "react";
import { Said } from "./Said.tsx";

export function Refusal(
	{ id, kind = "failure", said, next, children }: {
		/** Names the line that says what happened. */
		id?: string;
		/** Failure is an act that did not go through. Warning is a condition that
		 * stands until something changes. */
		kind?: "failure" | "warning";
		said: string;
		next?: string;
		children?: ReactNode;
	},
) {
	return (
		<div className="refusal" data-kind={kind}>
			<div className="refusal-said" role="alert">
				<Said id={id} kind={kind} announced={false} copies>{said}</Said>
				{next != null && <p className="refusal-next">{next}</p>}
			</div>
			{children != null && <div className="actions">{children}</div>}
		</div>
	);
}
