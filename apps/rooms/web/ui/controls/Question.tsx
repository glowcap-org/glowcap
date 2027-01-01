// A question whose answers can each open more of the form, on top of the plain
// answers in `Choices.tsx`. It takes the answers as a list, so a caller says
// what each means and never lays one out.

import type { CSSProperties, ReactNode } from "react";
import { Choice, Choices } from "./Choices.tsx";

/** One answer of a `Question`: its name and the sentence under it. */
export interface QuestionAnswer<Key extends string> {
	readonly key: Key;
	readonly name: string;
	readonly said: ReactNode;
	/** This answer can't be chosen, whatever the rest of the question allows. */
	readonly barred?: boolean;
	/** What stands under the answer while it is chosen. */
	readonly opens?: ReactNode;
}

/** One question asked as a short list of named answers. An answer can open more
 * of the form beneath itself while it is the chosen one, such as a count's box
 * or a custom set's checkboxes. */
export function Question<Key extends string>(
	{ id, label, answers, chosen, busy = false, disabled = false, onChoose }: {
		/** The label's id, which also groups the answers. */
		id: string;
		label: string;
		answers: readonly QuestionAnswer<Key>[];
		chosen: Key;
		/** The form this question sends is in flight, as `Choice` takes it. */
		busy?: boolean;
		disabled?: boolean;
		onChoose(key: Key): void;
	},
) {
	return (
		<div
			className="question"
			style={{ "--answers": answers.length, "--rows": answers.length + 1 } as CSSProperties}
		>
			<p className="group-label" id={id}>{label}</p>
			<Choices labelledBy={id}>
				{answers.map(({ key, name, said, barred = false, opens }) => (
					<div className="choice-row" key={key}>
						<Choice
							name={id}
							value={key}
							checked={chosen === key}
							busy={busy && !barred}
							disabled={disabled || barred}
							onChange={() => onChoose(key)}
						>
							<strong>{name}</strong>
							{said}
						</Choice>
						{chosen === key && opens}
					</div>
				))}
			</Choices>
		</div>
	);
}
