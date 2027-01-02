// A list's heading, which is also what opens the questions that narrow it.
//
// It hangs off the heading, because a bar of its own over the list would be a
// second heading saying nothing most of the time. Closed it says how much of
// the list is on screen. Open it is a panel with room for every question, one
// under the next, each with the same amount of space as the one above it.
//
// It draws whatever questions it is given and knows nothing about any single
// one. A question with a set of answers is a well of rows, a question with a
// typed answer is a field, and adding either kind changes nothing here.

import { type ReactNode, useEffect, useRef, useState } from "react";
import {
	filterChangeSaid,
	filterChooseSaid,
	filterCountSaid,
	filterNothingToChoose,
	filterPanelLabel,
	filterShowEverything,
} from "../../../lib/text/rail.ts";
import { Checkbox } from "./Checkbox.tsx";
import { Icon } from "./icons.tsx";
import { MenuLayer, useMenu } from "./Menu.tsx";
import { identifierField } from "../behavior/field.ts";
import { useProgress } from "../behavior/presentation.ts";
import {
	anyAsked,
	askedNothing,
	type FilterAnswers,
	offKey,
	type Question,
	setTyped,
	toggleChoice,
} from "./list_filter.ts";

/** One answer to tick. While the list is on its way to it, the row that was
 * pressed says so. */
function AnswerRow({ id, checked, waiting, disabled, onChange, children }: {
	id?: string;
	checked: boolean;
	waiting: boolean;
	disabled?: boolean;
	onChange: () => void;
	children: ReactNode;
}) {
	const progress = useProgress(waiting);
	return (
		<label className="check-row filter-choice">
			<Checkbox id={id} checked={checked} busy={waiting} disabled={disabled} onChange={onChange} />
			<span className="filter-choice-said">{children}</span>
			{progress && <span className="filter-wait progress-ring" data-arrival="fade" aria-hidden="true" />}
		</label>
	);
}

/** A question whose answers are whatever the reader types. */
function TypedAsk(
	{ filter, criterion, answers, onAnswers }: {
		filter: string;
		criterion: Extract<Question, { kind: "text" }>;
		answers: FilterAnswers;
		onAnswers: (answers: FilterAnswers) => void;
	},
) {
	const id = `${filter}-${criterion.id}`;
	return (
		<div className="filter-ask">
			<label className="filter-label" htmlFor={id}>{criterion.label}</label>
			<input
				id={id}
				className="filter-field"
				type="text"
				enterKeyHint="done"
				placeholder={criterion.placeholder}
				value={answers.typed.get(criterion.id) ?? ""}
				onChange={(e) => onAnswers(setTyped(answers, criterion.id, e.target.value))}
				{...identifierField}
			/>
		</div>
	);
}

/** A question with a known set of answers, each of which can be turned off.
 *
 * A list of rows in a well gives one answer per row. Every answer is included
 * or excluded on its own, and none of them is a
 * choice between the others. The page's own `Checkbox` answers each row, and
 * the whole row is its label, so pressing anywhere on the line is pressing the
 * answer.
 *
 * What is left here is the question: its name, what its answers are called, and
 * what turning one off means. */
function ChoiceAsk(
	{ filter, criterion, answers, disabled, waiting, onPress }: {
		filter: string;
		criterion: Extract<Question, { kind: "choices" }>;
		answers: FilterAnswers;
		disabled?: boolean;
		/** The answer the list is on its way to. */
		waiting: string | null;
		onPress: (key: string, answers: FilterAnswers) => void;
	},
) {
	const labelId = `${filter}Label-${criterion.id}`;
	return (
		<div className="filter-ask">
			<span className="filter-label" id={labelId}>{criterion.label}</span>
			{criterion.choices.length === 0
				? <span className="filter-none">{filterNothingToChoose}</span>
				: (
					<div className="filter-choices" role="group" aria-labelledby={labelId}>
						{criterion.choices.map((choice) => {
							const key = offKey(criterion.id, choice.value);
							return (
								<AnswerRow
									key={key}
									checked={!answers.off.has(key)}
									waiting={waiting === key}
									disabled={disabled}
									onChange={() => onPress(key, toggleChoice(answers, key))}
								>
									{choice.said}
								</AnswerRow>
							);
						})}
					</div>
				)}
		</div>
	);
}

/** The heading of the list `id` names. */
export function ListFilter(
	{ id, title, anchor, criteria, answers, count, disabled, reading = false, refused = "", onAnswers }: {
		id: string;
		/** What the list under this heading is called. The heading is the press
		 * target, so the words are the control's own label as well. */
		title: string;
		/** What the panel spans, for a list in a rail that is no wider than the
		 * panel. On its own, the panel is as wide as its questions need. */
		anchor?: { current: HTMLElement | null };
		criteria: readonly Question[];
		answers: FilterAnswers;
		/** How much of the list the answers leave, as numbers alone. A list still
		 * on its way to them has none. */
		count?: string;
		/** The list cannot be narrowed now. */
		disabled?: boolean;
		/** The list is being read for the answers just given. */
		reading?: boolean;
		/** Why the last answers could not be read. The list says it aloud, and the
		 * panel shows it to a reader it covers the list from. */
		refused?: string;
		onAnswers: (answers: FilterAnswers) => void;
	},
) {
	const { open, setOpen, holder, trigger, layer } = useMenu();
	const panel = useRef<HTMLDivElement>(null);
	const asked = anyAsked(criteria, answers);
	const [pressed, setPressed] = useState("");
	const waiting = reading ? pressed : null;
	const press = (key: string, next: FilterAnswers) => {
		setPressed(key);
		onAnswers(next);
	};
	// The panel exists to be answered, so the first thing in it takes the caret
	// as it opens. Asked of the panel rather than named question by question,
	// since which question is first is the list's to say.
	useEffect(() => {
		if (!open) return;
		panel.current?.querySelector<HTMLElement>("input, button")?.focus();
	}, [open]);
	return (
		<div className="list-filter" ref={holder}>
			<button
				id={id}
				type="button"
				className="list-filter-head"
				ref={trigger}
				// A disclosure over a group, so `haspopup` would promise what it
				// does not open.
				aria-expanded={open}
				aria-controls={`${id}Panel`}
				// Both halves are said out loud, because a reader using the
				// accessible name is given no punctuation to tell them apart.
				aria-label={asked && count != null
					? filterChangeSaid(title, filterCountSaid(count))
					: filterChooseSaid(title)}
				onClick={() => setOpen((was) => !was)}
			>
				<span className="list-filter-title">{title}</span>
				<Icon name="filter" size={12} />
				{asked && count != null && <span className="list-filter-count">{count}</span>}
			</button>
			{open && (
				<MenuLayer holder={holder} anchor={anchor} layer={layer}>
					<div
						id={`${id}Panel`}
						className="filter-panel"
						ref={panel}
						role="group"
						aria-label={filterPanelLabel}
					>
						{criteria.map((criterion) => (
							criterion.kind === "text"
								? (
									<TypedAsk
										key={criterion.id}
										filter={id}
										criterion={criterion}
										answers={answers}
										onAnswers={onAnswers}
									/>
								)
								: (
									<ChoiceAsk
										key={criterion.id}
										filter={id}
										criterion={criterion}
										answers={answers}
										disabled={disabled}
										waiting={waiting}
										onPress={press}
									/>
								)
						))}
						{
							/* The way back out, drawn as one more answer in a well of
							   its own, because that is what it is: every question
							   above narrows the list, and this is the row that says
							   none of them do. It carries no count. The heading that
							   opened this panel already says how much of the list is
							   on screen, and a second copy under the questions is the
							   same fact twice.

							   It is ticked when nothing is hidden and inert while it
							   is ticked. Turning it off would have to mean showing
							   less than everything, and there is no such thing to
							   mean. A reader hides rows by answering the questions
							   above, and this is only how they come back. */
						}
						<div className="filter-choices">
							<AnswerRow
								id={`${id}Clear`}
								checked={!asked}
								waiting={waiting === ""}
								disabled={!asked || disabled}
								onChange={() => press("", askedNothing)}
							>
								{filterShowEverything}
							</AnswerRow>
						</div>
						{refused !== "" && (
							<p className="filter-refused" data-arrival="fade" aria-hidden="true">{refused}</p>
						)}
					</div>
				</MenuLayer>
			)}
		</div>
	);
}
