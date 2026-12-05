// A labeled yes-or-no mark for a form row.
//
// The switch next door answers "is this in force" and flips things that
// apply at once. A checkbox answers "include this" inside a form that still
// has its own submit. It stays a native input (forms, labels, and keyboards
// already know one) and the stylesheet draws it in the design system's
// field language: the field fill and lift at rest, the accent with a drawn
// check when chosen. The visible row label lives beside it in a `check-row`
// label, so the control needs no aria of its own.

import type { ComponentPropsWithRef } from "react";
import { classNames } from "./classes.ts";
import { busyChange } from "./presentation.ts";

type CheckboxProps = Omit<ComponentPropsWithRef<"input">, "type" | "children"> & {
	/** The checkbox's form is in flight. Enter in a checkbox sends its form, so
	 * a busy one keeps the keyboard and refuses the change (`busyChange`). Busy
	 * wins over `disabled`, so a caller gives `busy` only to a control the
	 * person could otherwise use. */
	busy?: boolean;
};

export function Checkbox({ className, busy = false, disabled, onChange, ...input }: CheckboxProps) {
	return (
		<input
			{...input}
			{...busyChange(busy, disabled, onChange)}
			type="checkbox"
			className={classNames("checkbox", className)}
		/>
	);
}
