// Narrowing a list, ticking rows of it, and the one act on all that are ticked.
//
// A search finds rows by their words, and rows such as private rooms have none
// to search for. So a list of rooms is narrowed by what its rows are, from its
// heading. The directory answers for all it holds, and Select all ticks the rows
// that leaves. The act then takes each row by its own name, never by a rule that
// could match a row the reader did not see.

import { type ReactNode, useCallback, useEffect, useMemo, useState } from "react";
import {
	operatorChoiceDropped,
	operatorChoiceLoading,
	operatorChoiceMembers,
	opsSweepKeep,
	type RetiringWords,
	sweepStop,
} from "../../../lib/text/operator.ts";
import { asking } from "../../../lib/text/ops.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { useSessionActs } from "../session/acts.ts";
import type { FilterAnswers } from "../controls/list_filter.ts";
import { Said } from "../controls/Said.tsx";
import { Tick, TickAll, TickBar } from "../controls/TickBar.tsx";
import { filterTerms, type OperatorFilter, sameList } from "../../../lib/operator_vocabulary.ts";
import type { RoomsOperatorState } from "../state/operations/capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import {
	type ChoiceCategory,
	filterAnswers,
	filterBy,
	type ListRow,
	listRow,
	listRows,
	perList,
} from "./operator_choice.ts";
import { MAX_OPERATOR_ROWS } from "../state/operations/operator_facts.ts";
import { planChoice } from "./operator_retiring.ts";
import { useOperatorRun } from "./operator_run.tsx";
import { useReading } from "./reading.ts";

type Ticks = Partial<Record<ChoiceCategory, ReadonlySet<string>>>;

/** Why a list could not be read as its reader asked. It goes once the lists
 * are read again. */
interface Unread {
	category: ChoiceCategory;
	why: string;
	state: RoomsOperatorState;
	/** It was read for a filter. */
	narrowed: boolean;
}

export type OperatorChoice = ReturnType<typeof useOperatorChoice>;

export function useOperatorChoice(state: RoomsOperatorState) {
	const acts = useSessionActs();
	const { sweeping } = useOperatorActivity();
	const [ticks, setTicks] = useState<Ticks>({});
	const [unread, setUnread] = useState<Unread | null>(null);

	const rows = useMemo(() => perList((category) => listRows(state, category)), [state]);
	/** The rows of each list its reader can tick. */
	const open = useMemo(() => perList((category) => rows[category].filter((row) => !row.fixed)), [rows]);
	const chosen = useMemo(
		() => perList((category) => open[category].filter(({ key }) => ticks[category]?.has(key))),
		[open, ticks],
	);

	// A tick is only ever on a row the reader sees. Rows ticked under one search
	// or filter are not the rows another shows, and a row that leaves takes its
	// tick, so one that comes back by the same name comes back without it.
	const [seen, setSeen] = useState(state);
	if (seen !== state) {
		setSeen(state);
		setTicks(
			perList((category) =>
				ticks[category] != null && sameList(seen, state, category)
					? new Set(chosen[category].map(({ key }) => key))
					: undefined
			),
		);
	}

	const more = (category: ChoiceCategory) =>
		state.next[category] != null && state[category].length < MAX_OPERATOR_ROWS;
	const ended = (category: ChoiceCategory, why: string, narrowed: boolean) =>
		setUnread(why === "" ? null : { category, why, state, narrowed });
	const rest = useReading<ChoiceCategory>((category, why) => {
		ended(category, why, false);
		if (why === "") {
			setTicks((prior) => ({ ...prior, [category]: new Set(open[category].map(({ key }) => key)) }));
		}
	});
	const narrowing = useReading<{ category: ChoiceCategory; filter: OperatorFilter }>(({ category }, why) =>
		ended(category, why, true)
	);
	/** The filter its reader last asked for, which the rows may still be on
	 * their way to answering. */
	const filter = narrowing.asked?.filter ?? state.filter;
	const { stop } = rest;
	useEffect(() => stop, [stop, state.search, filter]);

	/** Whether `category` ticks its rows at all. One row has its own act, unless
	 * it is what is left of rows that were ticked together. */
	const offered = (category: ChoiceCategory) =>
		state.next[category] != null || open[category].length > (ticks[category] == null ? 1 : 0);
	return {
		answers: (category: ChoiceCategory) => filterAnswers(category, filter),
		narrowed: (category: ChoiceCategory) => filterTerms(filter, category).length > 0,
		/** Ask the directory for `category` narrowed by `answers`. */
		narrow(category: ChoiceCategory, answers: FilterAnswers) {
			const next = filterBy(category, filter, answers);
			setUnread(null);
			void narrowing.read(
				{ category, filter: next },
				() => acts.searchOperator(state.selection, undefined, next),
			);
		},
		/** Whether the rows of `category` are not yet what its panel asks for. */
		narrowing: (category: ChoiceCategory) => narrowing.asked?.category === category,
		offered,
		open,
		chosen,
		/** Whether every row the page can hold is ticked. */
		every: (category: ChoiceCategory) =>
			chosen[category].length > 0 && chosen[category].length === open[category].length && !more(category),
		/** Whether rows are ticked or about to be, which holds every row in its place. */
		holding: rest.asked != null || Object.values(chosen).some((rows) => rows.length > 0),
		reading: rest.asked,
		/** Why `category` could not be read or narrowed as asked. */
		unread: (category: ChoiceCategory) => unread?.category === category && unread.state === state ? unread : null,
		/** Tick every row `category` holds, the ones not read yet included. */
		all(category: ChoiceCategory) {
			setUnread(null);
			void rest.read(category, async (on) =>
				more(category)
					? await acts.runOperatorInventoryAction(
						state.selection,
						() => acts.loadMoreOperator(category, on),
					)
					: "");
		},
		/** Leave a list being read as it was. */
		stop: rest.stop,
		clear(category: ChoiceCategory) {
			setUnread(null);
			setTicks((prior) => ({ ...prior, [category]: new Set() }));
		},
		/** The box that ticks one row. `name` says which to a screen reader. */
		tick<C extends ChoiceCategory>(category: C, row: RoomsOperatorState[C][number], name: string): ReactNode {
			const { key, fixed } = listRow(category, row);
			if (fixed || !offered(category)) return null;
			return (
				<Tick
					name={name}
					checked={ticks[category]?.has(key) ?? false}
					disabled={sweeping || rest.asked === category}
					onTick={(ticked) => {
						const next = new Set(ticks[category]);
						if (ticked) next.add(key);
						else next.delete(key);
						setTicks((prior) => ({ ...prior, [category]: next }));
					}}
				/>
			);
		},
	};
}

/** The head of a list whose rows can be ticked: the box for all of them, then
 * how many are ticked and the act on them. */
export function OperatorChoiceBar(
	{ category, words, state, choice, scopeReady }: {
		category: ChoiceCategory;
		words: RetiringWords;
		state: RoomsOperatorState;
		choice: OperatorChoice;
		scopeReady: boolean;
	},
) {
	const acts = useSessionActs();
	const activity = useOperatorActivity();
	const askId = `operatorChoiceAsk-${category}`;
	const run = useOperatorRun(words, askId);
	const open: readonly ListRow[] = choice.open[category];
	const chosen = choice.chosen[category];
	const count = chosen.length;
	const every = choice.every(category);
	// A press ticks the rest. When the rest was refused, the next one clears.
	const last = choice.unread(category);
	const clears = every || count > 0 && last?.narrowed === false;
	const { selection, search, filter } = state;
	const loading = choice.reading === category;

	// A question is about the rows ticked when it was asked, as the directory
	// has them then: the rows stand still while they are ticked, so they are
	// read again before it is put. What it says and what it does come from that
	// one reading, so a room somebody joins while it stands is kept.
	const asked = chosen.map(({ key }) => key).join();
	const [question, setQuestion] = useState<{ asked: string; rows: readonly ListRow[] } | null>(null);
	const [unread, setUnread] = useState("");
	const confirming = scopeReady && question?.asked === asked && !run.running;
	const { clear } = run;
	const put = useCallback(() => {
		clear();
		setQuestion(null);
		setUnread("");
	}, [clear]);
	// These run before the question is put, so rows that changed as they were
	// read again do not take it away.
	useEffect(() => setQuestion(null), [asked, scopeReady]);
	useEffect(put, [put, search, filter]);
	const again = useReading<number>((before, why) => {
		setUnread(why || (count < before ? operatorChoiceDropped : ""));
		if (why === "" && scopeReady && count > 0) setQuestion({ asked, rows: chosen });
	});
	const rereading = again.asked != null;
	const occupied = question?.rows.filter(({ members = 0 }) => members > 0).length ?? 0;

	const narrowing = choice.narrowing(category);
	const locked = activity.sweeping || !scopeReady || narrowing;
	const refused = last?.why || unread;
	return (
		<TickBar>
			{run.running
				? <div className="tick-line" data-arrival="fade" key="run">{run.progress}</div>
				: (loading || choice.offered(category) && open.length > 0) && (
					<TickAll
						key="choose"
						id={`operatorChoiceAll-${category}`}
						count={count}
						every={every}
						clears={clears}
						reading={loading ? operatorChoiceLoading : undefined}
						disabled={locked || choice.reading != null && !loading}
						busy={loading || rereading || narrowing}
						onPress={() => {
							put();
							if (clears) choice.clear(category);
							else choice.all(category);
						}}
					>
						{loading
							? <Button variant="quiet" onClick={choice.stop}>{sweepStop}</Button>
							: count > 0 && !confirming && (
								<Button
									id={askId}
									variant="quiet"
									busy={rereading}
									aria-label={asking(words.chosen(count))}
									disabled={locked || activity.reading}
									onClick={() => {
										put();
										void again.read(
											count,
											() => acts.searchOperator(selection),
										);
									}}
								>
									{words.ask}
								</Button>
							)}
					</TickAll>
				)}
			{confirming && (
				<Confirm
					id={`operatorChoice-${category}`}
					label={words.chosen(count)}
					say={
						<>
							{words.effect(count)}
							{occupied > 0 && <>{" "}{operatorChoiceMembers(occupied, count)}</>}
						</>
					}
					keep={count === 1 ? sessionConfirmKeep : opsSweepKeep}
					commit={words.chosen(count)}
					commitId={`operatorChoiceGo-${category}`}
					commitDisabled={activity.sweeping}
					waiting={activity.reading}
					onKeep={() => setQuestion(null)}
					onCommit={() => {
						put();
						const plan = planChoice(
							acts.operatorReach,
							category,
							state,
							question.rows.map(({ args }) => args),
						);
						if (typeof plan === "string") run.refuse(plan);
						else run.start(plan, count);
					}}
				/>
			)}
			{refused && <Said kind="failure">{refused}</Said>}
			{run.answer}
		</TickBar>
	);
}
