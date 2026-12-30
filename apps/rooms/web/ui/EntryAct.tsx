// One line of a well that offers acts: what the line is about, named as a
// thing, then the act that takes it, on the name's line at the column's right
// edge. A phone gives the name its own line and puts the act under it
// (entries.css). Each subject
// is a line of its own inside `EntryActs`, so a well never wraps a row of
// buttons into a ragged second row, and every such list is spaced the same
// way. `EntryRow` holds the acts of one subject, and `EntryAct` is the usual
// line with a single act.

import type { MouseEvent, ReactNode } from "react";
import { Button, type ButtonVariant } from "./Button.tsx";

export function EntryRow({ name, children }: { name: string; children: ReactNode }) {
	return (
		<li className="entry">
			<div className="entry-head" data-one-line>
				<span className="entry-name">{name}</span>
				<div className="actions">{children}</div>
			</div>
		</li>
	);
}

export function EntryAct(
	{ name, id, act, variant = "quiet", busy = false, disabled = false, onClick }: {
		name: string;
		id: string;
		act: string;
		variant?: ButtonVariant;
		/** The act's work is in flight, as `Button` takes it. */
		busy?: boolean;
		disabled?: boolean;
		onClick(event: MouseEvent<HTMLButtonElement>): void;
	},
) {
	return (
		<EntryRow name={name}>
			<Button id={id} type="button" variant={variant} busy={busy} disabled={disabled} onClick={onClick}>
				{act}
			</Button>
		</EntryRow>
	);
}

/** `busy` marks the list while a read decides which acts it offers. */
export function EntryActs({ children, busy = false }: { children: ReactNode; busy?: boolean }) {
	return <ul className="entries" data-acts aria-busy={busy || undefined}>{children}</ul>;
}
