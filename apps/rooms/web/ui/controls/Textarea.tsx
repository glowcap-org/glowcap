// The multi-line box of a form, the same box `Input` and `Select` draw. It
// owns the `field` class and forwards every attribute, so a caller passes the
// rows, the value, and the wiring and never the look.

import type { ComponentPropsWithRef } from "react";
import { classNames } from "./classes.ts";
import { busyField } from "../behavior/presentation.ts";

type TextareaProps = ComponentPropsWithRef<"textarea"> & {
	/** The field's form is in flight, as `Input` takes it. `busyField` owns how
	 * `busy` and `disabled` combine. */
	busy?: boolean;
};

export function Textarea({ className, busy = false, disabled, ...textarea }: TextareaProps) {
	return <textarea {...textarea} {...busyField(busy, disabled)} className={classNames("field", className)} />;
}
