import { classNames } from "./classes.ts";
import { busyPress, ControlProgress, useProgress } from "./presentation.ts";
// A labeled on/off control for a settings row.
//
// The press is the whole of the choice: there is no separate "apply". Callers
// decide what turning on costs (a modal to take a capability, a preference
// that sticks) and this only says whether the thing is in force.

import type { ComponentPropsWithRef } from "react";

type SwitchProps = Omit<ComponentPropsWithRef<"button">, "aria-checked" | "role" | "children"> & {
	checked: boolean;
	/** Accessible name. The visible row label is separate so the switch can sit
	 * at the end of a line without repeating it to the eye. */
	label: string;
	/** The press's verb is in flight: the switch keeps the keyboard and
	 * refuses the press until the answer lands (`busyPress`), and the thumb
	 * pulses once progress shows. Separate from `disabled`, which says the
	 * press is not on offer at all and applies only while the switch is not
	 * busy. */
	busy?: boolean;
};

export function Switch(
	{ checked, label, busy = false, disabled, onClick, className, type = "button", ...button }: SwitchProps,
) {
	const progress = useProgress(busy);
	return (
		<>
			<button
				{...button}
				{...busyPress(busy, disabled, onClick)}
				type={type}
				role="switch"
				className={classNames("switch", className)}
				aria-checked={checked}
				aria-label={label}
				data-busy={progress ? "true" : undefined}
			/>
			<ControlProgress active={progress} label={label} />
		</>
	);
}
