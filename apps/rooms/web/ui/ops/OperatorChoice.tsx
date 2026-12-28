// Narrowing a list, ticking rows of it, and the one act on all that are ticked.
//
// A search finds rows by their words, and rows such as private rooms have none
// to search for. So a list of rooms is narrowed by what its rows are, from its
// heading. The directory answers for all it holds, and Select all ticks the rows
// that leaves. The act then takes each row by its own name, never by a rule that
// could match a row the reader did not see.

import { type ReactNode, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
	operatorChoiceAll,
	operatorChoiceClear,
	operatorChoiceLoading,
	operatorChoiceMembers,
	operatorChoiceRest,
	operatorChoiceTick,
	operatorChosen,
	opsSweepKeep,
	type RetiringWords,
	sweepStop,
} from "../../../lib/text/operator.ts";
import { asking } from "../../../lib/text/ops.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import { actionRefusal } from "../async_action.ts";
import { Button } from "../Button.tsx";
import { Checkbox } from "../Checkbox.tsx";
import { Confirm } from "../Confirm.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { focusUnplaced } from "../focus.ts";
import type { FilterAnswers } from "../list_filter.ts";
import { Said } from "../Said.tsx";
import { filterTerms, type OperatorFilter, sameList } from "../../../lib/operator_vocabulary.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { useHeldBar } from "./held_bar.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import {
	choiceAct,
	type ChoiceCategory,
	filterAnswers,
	filterBy,
	type ListRow,
	listRow,
	listRows,
	perList,
} from "./operator_choice.ts";
import { MAX_OPERATOR_ROWS } from "./operator_projection.ts";
import { planChoice } from "./operator_retiring.ts";
import { useOperatorRun } from "./operator_run.tsx";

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

/** One read at a time, answered by `then` once the page has drawn what the read
 * brought. A newer read, `stop` or leaving the page ends the one before. */
function useReading<T>(then: (asked: T, refused: string) => void) {
	const [turn, setTurn] = useState<{ asked: T; refused?: string } | null>(null);
	const own = useRef<object | null>(null);
	useLayoutEffect(() => () => {
		own.current = null;
	}, []);
	useEffect(() => {
		if (turn?.refused == null) return;
		setTurn(null);
		then(turn.asked, turn.refused);
	}, [turn]);
	return {
		asked: turn?.asked,
		async read(asked: T, request: (on: () => boolean) => Promise<string>) {
			const mine = own.current = {};
			const on = () => own.current === mine;
			setTurn({ asked });
			const refused = await actionRefusal(() => request(on));
			if (on()) setTurn({ asked, refused });
		},
		stop() {
			own.current = null;
			setTurn(null);
		},
	};
}

export type OperatorChoice = ReturnType<typeof useOperatorChoice>;

export function useOperatorChoice(state: RoomsOperatorState) {
	const session = useRoomsSession();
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
	useEffect(() => rest.stop, [state.search, filter]);

	const refusal = (category: ChoiceCategory) =>
		unread?.category === category && unread.state === state ? unread : null;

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
				() => session.searchOperator(state.selection, undefined, next),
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
		/** Why `category` could not be read as asked. */
		unread: (category: ChoiceCategory) => refusal(category)?.why ?? "",
		/** Why `category` could not be narrowed as asked. */
		unnarrowed(category: ChoiceCategory) {
			const last = refusal(category);
			return last?.narrowed ? last.why : "";
		},
		/** Tick every row `category` holds, the ones not read yet included. */
		all(category: ChoiceCategory) {
			setUnread(null);
			void rest.read(category, async (on) =>
				more(category)
					? await session.runOperatorInventoryAction(
						state.selection,
						() => session.loadMoreOperator(category, on),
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
				<span className="ops-tick">
					<Checkbox
						aria-label={operatorChoiceTick(name)}
						checked={ticks[category]?.has(key) ?? false}
						disabled={sweeping || rest.asked === category}
						onChange={(event) => {
							const next = new Set(ticks[category]);
							if (event.currentTarget.checked) next.add(key);
							else next.delete(key);
							setTicks((prior) => ({ ...prior, [category]: next }));
						}}
					/>
				</span>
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
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const askId = `operatorChoiceAsk-${category}`;
	const allId = `operatorChoiceAll-${category}`;
	const run = useOperatorRun(words, askId);
	const open: readonly ListRow[] = choice.open[category];
	const chosen = choice.chosen[category];
	const count = chosen.length;
	const every = choice.every(category);
	// A press ticks the rest. When the rest was refused, the next one clears.
	const clears = every || count > 0 && choice.unread(category) !== "" && choice.unnarrowed(category) === "";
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
	const put = () => {
		run.clear();
		setQuestion(null);
		setUnread("");
	};
	// These run before the question is put, so rows that changed as they were
	// read again do not take it away.
	useEffect(() => setQuestion(null), [asked, scopeReady]);
	useEffect(put, [search, filter]);
	const again = useReading<true>((_, why) => {
		setUnread(why);
		if (why === "" && scopeReady && count > 0) setQuestion({ asked, rows: chosen });
	});
	const rereading = again.asked != null;
	const occupied = question?.rows.filter(({ members = 0 }) => members > 0).length ?? 0;

	// Stop leaves with the read it stops, and the act leaves with the ticks, so
	// the box takes the focus either one held.
	const drawn = useRef(false);
	useEffect(() => {
		if (drawn.current && focusUnplaced()) document.getElementById(allId)?.focus({ preventScroll: true });
		drawn.current = true;
	}, [count > 0, loading]);

	const narrowing = choice.narrowing(category);
	const locked = activity.sweeping || !scopeReady || narrowing;
	const refused = choice.unread(category) || unread;
	// The answer to a run stands where the run did, so its reader is not moved
	// back to the head of the list to hear it.
	const [left, setLeft] = useState(false);
	const answered = run.answer != null;
	const held = count > 0 || run.running || answered && !left;
	const bar = useHeldBar(held);
	// It lets go once its reader scrolls, types or presses anything else.
	useEffect(() => {
		setLeft(false);
		if (!answered) return;
		const page = document.documentElement;
		const leave = ({ type, target }: Event) => {
			const own = type === "pointerdown" && target instanceof Node && bar.current?.contains(target);
			if (!own) setLeft(true);
		};
		const acts = ["wheel", "touchmove", "pointerdown", "keydown"];
		for (const act of acts) page.addEventListener(act, leave, { passive: true });
		return () => {
			for (const act of acts) page.removeEventListener(act, leave);
		};
	}, [answered]);
	return (
		<div className="ops-choice" ref={bar} data-held={held || undefined}>
			{run.running
				? <div className="ops-choice-line" data-arrival="fade" key="run">{run.progress}</div>
				: (loading || choice.offered(category) && open.length > 0) && (
					<div className="ops-choice-line" data-arrival="fade" key="choose">
						<label className="check-row">
							<Checkbox
								id={allId}
								aria-label={clears
									? operatorChoiceClear(count)
									: count > 0
									? operatorChoiceRest(count)
									: operatorChoiceAll}
								checked={count > 0}
								ref={(box) => {
									if (box != null) {
										box.indeterminate = count > 0 && !every;
									}
								}}
								disabled={locked || choice.reading != null && !loading}
								busy={loading || rereading || narrowing}
								onChange={() => {
									put();
									if (clears) {
										choice.clear(category);
									} else choice.all(category);
								}}
							/>
							<span role="status">
								{loading
									? operatorChoiceLoading
									: count > 0
									? operatorChosen(count)
									: operatorChoiceAll}
							</span>
						</label>
						{loading
							? (
								<div className="actions" data-arrival="fade" key="stop">
									<Button variant="quiet" onClick={choice.stop}>{sweepStop}</Button>
								</div>
							)
							: count > 0 && (
								<div className="actions" data-arrival="fade" key="act">
									<Button
										id={askId}
										variant="quiet"
										busy={rereading}
										aria-label={asking(words.chosen(count))}
										disabled={locked || activity.reading || confirming}
										onClick={() => {
											put();
											void again.read(
												true,
												() => session.searchOperator(selection),
											);
										}}
									>
										{words.ask}
									</Button>
								</div>
							)}
					</div>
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
						setQuestion(null);
						const plan = planChoice(session.operatorReach, category, state, question.rows.map(choiceAct));
						if (typeof plan === "string") run.refuse(plan);
						else run.start(plan, count);
					}}
				/>
			)}
			{refused && <Said kind="failure">{refused}</Said>}
			{run.answer}
		</div>
	);
}
