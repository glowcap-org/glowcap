// One bulk act on a list while it runs: the count, Stop, and the answer it
// leaves. The rows a search matches and the rows a reader ticked both go this
// way.
//
// It is not one call. A plan retires a few rows and answers how many are left,
// so each turn stays short, the number the reader watches is the directory's
// own, and Stop is real rather than a cancel button over an act that already
// left. A row that is refused does not stop the rows after it, and the first
// reason is said at the end. A directory that cannot do the act at all does.

import { withCleanup } from "../behavior/async_action.ts";
import { type ReactNode, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import {
	type RetiringWords,
	sweepKept,
	sweepLeft,
	sweepRefused,
	sweepStop,
	sweepStopped,
	sweepStopping,
} from "../../../lib/text/operator.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { Button } from "../controls/Button.tsx";
import type { OperatorSweepPlan } from "./operator_retiring.ts";
import { focusUnplaced } from "../behavior/focus.ts";
import { useSayLate } from "../behavior/late_refusal.ts";
import { MAX_OPERATOR_RETIRE_BATCH } from "../../../lib/generated/application_data.ts";
import { Said } from "../controls/Said.tsx";
import { useOperatorActivity } from "./operator_activity.tsx";

interface OperatorRun {
	readonly running: boolean;
	/** The count and Stop, while rows are going. */
	readonly progress: ReactNode;
	/** What the last run did, or why it could not. */
	readonly answer: ReactNode;
	/** Run `plan` over the `total` rows it is for. */
	start(plan: OperatorSweepPlan, total: number): void;
	/** Say why nothing started. */
	refuse(why: string): void;
	/** Put the last answer away. */
	clear(): void;
}

/** `askId` is the button that asks, which takes focus from a run that leaves
 * no answer. */
export function useOperatorRun(words: RetiringWords, askId: string): OperatorRun {
	const activity = useOperatorActivity();
	const sayLate = useSayLate();
	const [turn, setTurn] = useState<{ done: number; left: number; stopping: boolean } | null>(null);
	/** What went, and why the rest did not. */
	const [ended, setEnded] = useState({ said: "", why: "" });
	const clear = useCallback(
		() => setEnded((last) => last.said === "" && last.why === "" ? last : { said: "", why: "" }),
		[],
	);
	const running = turn != null;
	const stopped = useRef(false);
	useLayoutEffect(() => () => {
		stopped.current = true;
	}, []);
	// The control that limits a run is where the reader is while it runs, and
	// the run's answer is where they are when it ends.
	const stop = useRef<HTMLButtonElement>(null);
	const answer = useRef<HTMLDivElement>(null);
	const ran = useRef(false);
	useEffect(() => {
		if (running) ran.current = true;
		else if (!ran.current) return;
		if (!focusUnplaced()) return;
		if (running) stop.current?.focus();
		else (answer.current ?? document.getElementById(askId))?.focus();
	}, [running, askId]);

	const run = async (plan: OperatorSweepPlan, total: number) => {
		if (!activity.beginSweep()) return;
		stopped.current = false;
		setTurn({ done: 0, left: total, stopping: false });
		setEnded({ said: "", why: "" });
		let retired = 0;
		let remaining = total;
		let firstRefusal = "";
		const refused = (why: string) => {
			setEnded({ said: retired > 0 ? words.done(retired) : "", why: sweepKept(why, remaining) });
			sayLate(why, (refusal) => sweepRefused(refusal, words, retired, remaining));
		};
		return await withCleanup(async () => {
			while (!stopped.current) {
				const answer = await plan.retireBatch(MAX_OPERATOR_RETIRE_BATCH);
				if (typeof answer === "string") {
					// What this batch did is not known, so no count of what stayed is.
					setEnded({ said: retired > 0 ? words.done(retired) : "", why: answer });
					sayLate(answer, (why) => retired > 0 ? `${words.done(retired)} ${why}` : why);
					setTurn(null);
					await plan.refresh();
					return;
				}
				retired += answer.retired;
				remaining = answer.remaining;
				setTurn({ done: retired, left: remaining, stopping: stopped.current });
				if (answer.next === "blocked") {
					firstRefusal = answer.refused;
					break;
				}
				if (!firstRefusal) firstRefusal = answer.refused;
				if (answer.next === "done") break;
			}
			setTurn(null);
			if (firstRefusal !== "") {
				refused(firstRefusal);
			} else if (stopped.current && remaining > 0) {
				setEnded({ said: sweepStopped(words, retired), why: "" });
				sayLate(sweepLeft(words, retired, remaining), (why) => why);
			} else {
				setEnded({ said: words.done(retired), why: "" });
			}
			await plan.refresh();
		}, () => {
			setTurn(null);
			activity.endSweep();
		}, (error) => {
			refused(refusalText(error));
		});
	};

	// The count moves with every row. A screen reader hears it in quarters.
	const { done, left, stopping } = turn ?? { done: 0, left: 0, stopping: false };
	const quarter = Math.max(1, Math.ceil((done + left) / 4));
	const spoken = done - done % quarter;
	const { said, why } = ended;

	return {
		running,
		start: (plan, total) => void run(plan, total),
		refuse: (why) => setEnded({ said: "", why }),
		clear,
		progress: running && (
			<>
				<span className="ops-sweep-progress" aria-hidden="true">{words.running(done, left)}</span>
				<span className="unseen" role="status">
					{words.running(spoken, left + done - spoken)}
				</span>
				<Button
					ref={stop}
					type="button"
					variant="danger"
					busy={stopping}
					busyLabel={sweepStopping}
					busyDelay={0}
					onClick={() => {
						stopped.current = true;
						setTurn({ done, left, stopping: true });
					}}
				>
					{sweepStop}
				</Button>
			</>
		),
		answer: running || said === "" && why === "" ? null : (
			<div ref={answer} tabIndex={-1}>
				{said !== "" && <Said kind="success">{said}</Said>}
				{why !== "" && <Said kind="failure">{why}</Said>}
			</div>
		),
	};
}
