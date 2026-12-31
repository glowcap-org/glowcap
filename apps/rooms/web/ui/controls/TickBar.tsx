// A list whose rows can be ticked: the box on each row, and the head that ticks
// them all, says how many are ticked and holds the acts on them.
//
// The list keeps its own ticks, because only it knows when a row is still the
// row that was ticked. Mark the list `data-ticks` to give the boxes a column.

import { type ReactNode, useEffect, useRef } from "react";
import { tickRow, ticksAll, ticksChosen, ticksClear, ticksRest } from "../../../lib/text/ticks.ts";
import { Checkbox } from "./Checkbox.tsx";
import { focusUnplaced } from "../behavior/focus.ts";
import { useListBar } from "./list_bar.ts";

/** The box that ticks one row. `name` says which to a screen reader. */
export function Tick({ name, checked, disabled, onTick }: {
	name: string;
	checked: boolean;
	disabled?: boolean;
	onTick(ticked: boolean): void;
}) {
	return (
		<span className="tick">
			<Checkbox
				aria-label={tickRow(name)}
				checked={checked}
				disabled={disabled}
				onChange={(event) => onTick(event.currentTarget.checked)}
			/>
		</span>
	);
}

/** What a row is called, which ticks it too when it has a box. */
export function TickName({ tick, children }: { tick?: ReactNode; children: ReactNode }) {
	return tick
		? <label className="entry-name">{tick}{children}</label>
		: <span className="entry-name">{children}</span>;
}

/** The head of the list. It stays in reach while the rows scroll, with
 * whatever is asked or answered about the ticked rows inside it. */
export function TickBar({ children }: { children: ReactNode }) {
	return <div className="tick-bar" ref={useListBar()}>{children}</div>;
}

/** The head's line: the box for every row, and as children the acts on the
 * `count` ticked ones. */
export function TickAll({ id, count, every, clears = every, reading, disabled, busy, onPress, children }: {
	id: string;
	count: number;
	/** Every row is ticked. */
	every: boolean;
	/** The next press takes the ticks away. */
	clears?: boolean;
	/** What is said in place of the count while more rows are read. */
	reading?: string;
	disabled?: boolean;
	busy?: boolean;
	onPress(): void;
	children?: ReactNode;
}) {
	// An act leaves once it is pressed or the ticks go, and a stop with the read
	// it stops, so the box takes the focus either one held.
	const held = useRef(false);
	useEffect(() => {
		if (!held.current || !focusUnplaced()) return;
		held.current = false;
		document.getElementById(id)?.focus({ preventScroll: true });
	});
	return (
		<div className="tick-line" data-arrival="fade">
			<label className="check-row">
				<Checkbox
					id={id}
					aria-label={clears ? ticksClear(count) : count > 0 ? ticksRest(count) : ticksAll}
					checked={count > 0}
					ref={(box) => {
						if (box != null) box.indeterminate = count > 0 && !every;
					}}
					disabled={disabled}
					busy={busy}
					onChange={onPress}
				/>
				<span role="status">{reading ?? (count > 0 ? ticksChosen(count) : ticksAll)}</span>
			</label>
			{(reading != null || count > 0) && (
				<div
					className="actions"
					data-arrival="fade"
					key={reading == null ? "acts" : "stop"}
					onFocus={() => held.current = true}
					onBlur={() => held.current = false}
				>
					{children}
				</div>
			)}
		</div>
	);
}
