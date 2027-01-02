// One list the directory holds, as every operator section draws it: its name
// and count, what it is, its rows or why there are none, the way to more of
// them, and the acts on many of them at once.

import { type ReactNode, useRef } from "react";
import {
	type MatchingWords,
	operatorListFull,
	operatorLoadMore,
	operatorNothingMatches,
	operatorSearching,
	type RetiringWords,
} from "../../../lib/text/operator.ts";
import { Button } from "../controls/Button.tsx";
import { useSessionActs } from "../session/acts.ts";
import { useFocusHeir } from "../behavior/focus_heir.ts";
import { ListFilter } from "../controls/ListFilter.tsx";
import type { RoomsOperatorState } from "../state/operations/capabilities.ts";
import type { OperatorActs } from "./operator_acts.tsx";
import { MAX_OPERATOR_ROWS } from "../state/operations/operator_facts.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { narrowed, OPERATOR_CATEGORIES, type OperatorCategory } from "../../../lib/operator/vocabulary.ts";
import { type OperatorChoice, OperatorChoiceBar } from "./OperatorChoice.tsx";
import { type ChoiceCategory, LIST_QUESTIONS } from "./operator_choice.ts";
import { MovingRows } from "../controls/MovingRows.tsx";
import { OperatorSweep } from "./OperatorSweep.tsx";
import { Section } from "./Section.tsx";

export interface InventoryWords {
	readonly title: string;
	readonly lead: string;
	/** What an empty list says of the whole directory. */
	readonly empty: string;
}

export function OperatorInventory(
	{ id, titleId, wellId, category, words, state, acts, scopeReady, choose, children }: {
		id: string;
		titleId?: string;
		wellId?: string;
		category: OperatorCategory;
		words: InventoryWords;
		state: RoomsOperatorState;
		acts: OperatorActs;
		/** The search box says what these rows answer. */
		scopeReady: boolean;
		/** The act on many of these rows, for a list that has one. The directory
		 * takes some lists by a search as well as by the rows ticked. */
		choose?: { category: ChoiceCategory; words: RetiringWords | MatchingWords; choice: OperatorChoice };
		/** The rows, drawn only when there are some. */
		children: ReactNode;
	},
) {
	const sessionActs = useSessionActs();
	const activity = useOperatorActivity();
	const more = `more:${category}`;
	// A row that leaves hands focus to the row that takes its place, and the
	// last page takes Load more with it, so its reader stays at the list's end.
	// The title takes focus from a list left empty. A control that leaves a
	// row still here is that row's to answer for, as a question is.
	const list = useRef<MovingRows>(null);
	/** The rows of the list, without the lists some rows hold. */
	const rows = (container: Element | null | undefined) =>
		[...container?.querySelectorAll("li") ?? []].filter((row) => row.parentElement?.closest("li") == null);
	const kept = useFocusHeir((from: { at: number; row: Element | undefined } | "end") => {
		if (from !== "end" && from.row?.isConnected) return null;
		const all = rows(list.current?.list.current);
		const at = Math.max(0, Math.min(from === "end" ? all.length : from.at, all.length - 1));
		// The rows from that place on, then those before it, nearest first.
		for (const row of [...all.slice(at), ...all.slice(0, at).reverse()]) {
			const controls = row.querySelectorAll<HTMLElement>("button:not(:disabled), a[href]");
			// A row with nothing to press takes focus itself.
			const control = controls[from === "end" ? controls.length - 1 : 0] ??
				(row.matches("[tabindex]") ? row : null);
			if (control != null) return control;
		}
		return document.querySelector<HTMLElement>(`#${CSS.escape(id)} .well-title`);
	});
	/** The row holding `control` and how many rows stand before it. */
	const placeOf = (control: Element, container: Element) => {
		const all = rows(container);
		const at = all.findIndex((row) => row.contains(control));
		return { at, row: all[at] };
	};
	const total = state.totals[category];
	const questions = choose && LIST_QUESTIONS[choose.category];
	const cut = narrowed(category, { search: "", filter: state.filter });
	// The heading stays while its reader narrows the list to nothing, and while
	// they widen it again.
	const asking = choose?.choice.narrowed(choose.category) ?? false;
	const narrowing = choose?.choice.narrowing(choose.category);
	const unread = choose?.choice.unread(choose.category);
	const full = state[category].length >= MAX_OPERATOR_ROWS;
	return (
		<Section
			id={id}
			titleId={titleId}
			wellId={wellId}
			title={words.title}
			count={cut ? undefined : total}
			heading={choose && questions && (total > 1 || cut || asking) && (
				<ListFilter
					id={`${id}Filter`}
					title={words.title}
					criteria={questions}
					answers={choose.choice.answers(choose.category)}
					count={cut ? String(total) : undefined}
					disabled={activity.sweeping}
					reading={narrowing}
					refused={unread?.narrowed ? unread.why : ""}
					onAnswers={(answers) => choose.choice.narrow(choose.category, answers)}
				/>
			)}
		>
			<p className="hint guidance">{words.lead}</p>
			{choose != null && <OperatorChoiceBar {...choose} state={state} scopeReady={scopeReady} />}
			{state[category].length === 0
				? (
					<p className="empty" data-arrival="fade">
						{narrowing
							? operatorSearching
							: narrowed(category, state)
							? operatorNothingMatches
							: words.empty}
					</p>
				)
				: (
					<MovingRows
						ref={list}
						data-ticks={choose?.choice.offered(choose.category) || undefined}
						{...kept.each(placeOf)}
					>
						{children}
					</MovingRows>
				)}
			{state.next[category] == null
				? null
				: full
				? <p className="hint">{operatorListFull}</p>
				: (
					<div {...kept.from("end")}>
						<div className="actions">
							<Button
								variant="quiet"
								busy={acts.busy(more)}
								// One list loads at a time, so each press hears its own answer.
								disabled={activity.sweeping ||
									OPERATOR_CATEGORIES.some((other) =>
										other !== category && acts.busy(`more:${other}`)
									)}
								onClick={() =>
									acts.run(more, { request: () => sessionActs.loadMoreOperator(category) })}
							>
								{operatorLoadMore}
							</Button>
						</div>
						{acts.refusal(more)}
					</div>
				)}
			{choose != null && "matching" in choose.words && (
				<OperatorSweep
					scopeReady={scopeReady && !narrowing}
					category={category}
					words={choose.words}
					inventory={state}
				/>
			)}
		</Section>
	);
}
