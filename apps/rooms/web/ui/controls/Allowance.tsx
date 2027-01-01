// How many of something to allow: none, a count, or as many as anyone asks
// for.
//
// Each is an answer of its own, so no number stands for another meaning, such
// as an empty box for unlimited. The count keeps its box inside the answer
// that uses it, and choosing another answer keeps what was typed there.

import type { ReactNode } from "react";
import { Field } from "./Field.tsx";
import { CountInput } from "./CountInput.tsx";
import { Question } from "./Question.tsx";

type AllowanceMode = "none" | "count" | "unlimited";
export interface AllowanceAnswer {
	readonly mode: AllowanceMode;
	/** The count typed, or `NaN` while its box holds no number. */
	readonly count: number;
}
export const NO_ALLOWANCE: AllowanceAnswer = { mode: "none", count: 1 };

/** How many an answer allows, or null when it sets no limit. */
export function allowanceOf({ mode, count }: AllowanceAnswer): number | null {
	if (mode === "unlimited") return null;
	return mode === "none" ? 0 : count;
}

/** The answer that allows exactly `allowed`. */
export function answerAllowing(allowed: number | null): AllowanceAnswer {
	if (allowed == null) return { ...NO_ALLOWANCE, mode: "unlimited" };
	return allowed === 0 ? NO_ALLOWANCE : { mode: "count", count: allowed };
}

/** Whether an answer can be sent: any but a count that is not a whole number
 * from 1 to `max`. */
export function allowanceFits({ mode, count }: AllowanceAnswer, max: number): boolean {
	return mode !== "count" || (Number.isInteger(count) && count >= 1 && count <= max);
}

export function Allowance({ id, label, words, answer, max, busy = false, disabled = false, onChange }: {
	/** The count box's own id, which the ids around it start with. */
	id: string;
	label: string;
	/** Each answer's name and the sentence under it, the count box's label and
	 * its two buttons', and what is said beside a count that does not fit. */
	words: {
		readonly none: readonly [name: string, said: string];
		readonly count: readonly [name: string, said: string];
		readonly unlimited: readonly [name: string, said: string];
		readonly box: string;
		readonly fewer: string;
		readonly more: string;
		readonly refused: string;
	};
	answer: AllowanceAnswer;
	/** The highest count to take. */
	max: number;
	/** The form this question sends is in flight, as `Choice` takes it. */
	busy?: boolean;
	disabled?: boolean;
	onChange(answer: AllowanceAnswer): void;
}) {
	const answerOf = (key: AllowanceMode, opens?: ReactNode) => ({
		key,
		name: words[key][0],
		said: words[key][1],
		opens,
	});
	const box = (
		<Field id={id} label={words.box} layout="inline" said={allowanceFits(answer, max) ? "" : words.refused}>
			{(wiring) => (
				<CountInput
					{...wiring}
					count={answer.count}
					max={max}
					fewer={words.fewer}
					more={words.more}
					busy={busy}
					disabled={disabled}
					onChange={(count) => onChange({ ...answer, count })}
				/>
			)}
		</Field>
	);
	return (
		<Question
			id={`${id}Label`}
			label={label}
			answers={[answerOf("none"), answerOf("count", box), answerOf("unlimited")]}
			chosen={answer.mode}
			busy={busy}
			disabled={disabled}
			onChoose={(mode) => onChange({ ...answer, mode })}
		/>
	);
}
