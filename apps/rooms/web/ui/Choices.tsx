// A set of answers to one question, where choosing one sets the others aside.
//
// `Choices` is the well the answers stand in, named by the question's label.
// `Choice` is one answer: an HTML radio input (forms, labels, and keyboards already
// know one) beside its words, whose bold first part names the answer. The
// stylesheet draws both in `forms.css`, so a caller passes what it asks and
// never the look.

import type { ComponentPropsWithRef, ReactNode } from "react";
import { busyChange } from "./presentation.ts";

export function Choices({ labelledBy, children }: { labelledBy: string; children: ReactNode }) {
	return <div className="choices" role="radiogroup" aria-labelledby={labelledBy}>{children}</div>;
}

type ChoiceProps = Omit<ComponentPropsWithRef<"input">, "type" | "children"> & {
	children: ReactNode;
	/** The answer's form is in flight. Enter in an answer sends its form, so a
	 * busy one keeps the keyboard and refuses the change (`busyChange`). Busy
	 * wins over `disabled`, so a caller gives `busy` only to a control the
	 * person could otherwise use. */
	busy?: boolean;
};

export function Choice({ children, busy = false, disabled, onChange, ...input }: ChoiceProps) {
	return (
		<label className="choice">
			<input {...input} {...busyChange(busy, disabled, onChange)} type="radio" />
			<span>{children}</span>
		</label>
	);
}
