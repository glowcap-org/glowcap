// A join-form field: one box, a prefix that looks like a preview, and the text.
//
// The prefix is the control: a directory mark that opens held locators, a hash
// that becomes a lock when the room is private, a picture of you that will one
// day set one. Hover and press live on that mark so the field reads as a name
// beside an identity, not as a box with a button stuck to its side.

import type { ComponentPropsWithRef, ReactNode } from "react";
import { classNames } from "../controls/classes.ts";

export function JoinField(
	{ invalid, children }: { invalid?: boolean; children: ReactNode },
) {
	return (
		<div className="join-field" data-invalid={invalid === true ? "true" : undefined}>
			{children}
		</div>
	);
}

/** The mark at the start of a join field. Geometry and interaction are the icon
 * button family's. The contents are whatever that field is about. The rail's
 * panel is the same field at a row's scale, so it asks for the small step. */
export function JoinPrefix({
	label,
	size = "normal",
	fixed = false,
	className,
	onClick,
	children,
	...button
}: {
	label: string;
	size?: "small" | "normal";
	/** The mark is not the reader's to change. It keeps the keyboard's stop, so
	 * its label still says why. */
	fixed?: boolean;
	children: ReactNode;
} & Omit<ComponentPropsWithRef<"button">, "aria-label" | "children" | "title" | "type">) {
	const classes = classNames("icon-button", "join-prefix", onClick && "join-prefix-action", className);
	return (
		<button
			{...button}
			onClick={fixed ? undefined : onClick}
			aria-disabled={fixed || undefined}
			type="button"
			className={classes}
			data-size={size}
			data-variant="ghost"
			data-tone="neutral"
			data-shape="rounded"
			aria-label={label}
			title={label}
		>
			{children}
		</button>
	);
}
