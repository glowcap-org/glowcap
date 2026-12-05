// The multi-line box of a form, the same box `Input` and `Select` draw. It
// owns the `field` class and forwards every attribute, so a caller passes the
// rows, the value, and the wiring and never the look.

import type { ComponentPropsWithRef } from "react";
import { classNames } from "./classes.ts";
import { busyField } from "./presentation.ts";

type TextareaProps = ComponentPropsWithRef<"textarea"> & {
	/** The field's form is in flight, as `Input` takes it (`busyField`). Busy
	 * wins over `disabled`, so a caller gives `busy` only to a control the
	 * person could otherwise use. */
	busy?: boolean;
};

export function Textarea({ className, busy = false, disabled, ...textarea }: TextareaProps) {
	return <textarea {...textarea} {...busyField(busy, disabled)} className={classNames("field", className)} />;
}
