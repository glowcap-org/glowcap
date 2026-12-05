// The text box of a form: `Field` wires a label, a hint, and a refusal around
// a control, and this is the control. It owns the `field` class that draws the
// box, so a caller passes the attributes that belong to what it asks (a type,
// the keyboard's corrections, the wiring `Field` hands it) and never the look.
// A select is the same box, in `Select.tsx`, and a textarea in `Textarea.tsx`.

import type { ComponentPropsWithRef } from "react";
import { classNames } from "./classes.ts";
import { busyField } from "./presentation.ts";

type InputProps = ComponentPropsWithRef<"input"> & {
	/** The field's form is in flight: the field holds its text and keeps the
	 * keyboard (`busyField`). A screen reader hears a busy field as read-only.
	 * Busy wins over `disabled`, so a caller gives `busy` only to a control the
	 * person could otherwise use. */
	busy?: boolean;
};

export function Input({ className, busy = false, disabled, ...input }: InputProps) {
	return <input {...input} {...busyField(busy, disabled)} className={classNames("field", className)} />;
}
