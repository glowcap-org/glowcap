// The box of a whole number with a small range: fewer, the number, more.
//
// The number is a text box anyone can type in, and the arrow keys step it, so
// the two buttons are for a pointer and stay out of the Tab order. It stands at
// the in-row height, because a count sits inside an answer more often than it
// is the answer. A port, which nobody steps through, is an `Input`.

import { Input } from "./Input.tsx";
import { IconButton } from "./IconButton.tsx";

export function CountInput(
	{ id, count, max, fewer, more, busy, disabled, describedBy, invalid, onChange }: {
		id: string;
		/** The count, or `NaN` while the box holds no number. */
		count: number;
		/** The highest count to take. The lowest is 1. */
		max: number;
		/** What the two buttons are called. */
		fewer: string;
		more: string;
		busy: boolean;
		disabled: boolean;
		describedBy: string | undefined;
		invalid: true | undefined;
		onChange(count: number): void;
	},
) {
	const closed = busy || disabled;
	// A count outside the range steps to its nearest end, and an empty box to 1.
	const step = (by: number) => onChange(Math.min(max, Math.max(1, Math.round(count || 0) + by)));
	return (
		<div className="count-input">
			<IconButton
				icon="minus"
				label={fewer}
				size="small"
				variant="ghost"
				tabIndex={-1}
				disabled={closed || count <= 1}
				onClick={() => step(-1)}
			/>
			<Input
				id={id}
				type="number"
				inputMode="numeric"
				min={1}
				max={max}
				value={Number.isNaN(count) ? "" : count}
				busy={busy}
				disabled={disabled}
				aria-describedby={describedBy}
				aria-invalid={invalid}
				onChange={(event) => onChange(event.currentTarget.valueAsNumber)}
			/>
			<IconButton
				icon="plus"
				label={more}
				size="small"
				variant="ghost"
				tabIndex={-1}
				disabled={closed || count >= max}
				onClick={() => step(1)}
			/>
		</div>
	);
}
