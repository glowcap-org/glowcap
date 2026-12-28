// Retiring everything an inventory matches, in batches the operator watches.
//
// The per-row act is the surgical one and stays where the row is. This is the
// other end of the same authority: when a search has narrowed an inventory to
// exactly the rows that should go, pressing once should not mean pressing
// three thousand times.
//
// It is not one call. The directory retires a bounded batch and
// answers how many matching rows it can still retire, so the turn stays short, the number the reader
// watches is the directory's own, and Stop is real rather than a cancel button
// over an act that already left. A sweep that meets a refusal on one row keeps
// going and reports the first reason at the end, because one row that changed
// under the sweep is not a reason to leave the rest.

import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
	type Counted,
	operatorSweepNoProgress,
	opsSweepKeep,
	sweepAction,
	sweepConfirmation,
	sweepDone,
	sweepLeft,
	sweepProgress,
	sweepRefused,
	sweepStop,
	sweepStopped,
	sweepStopping,
} from "../../../lib/text/ops.ts";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import { asking } from "../../../lib/text/operator.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { type OperatorSweepPlan, useRoomsSession } from "../controller/session.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { narrowed } from "../../../lib/operator_vocabulary.ts";
import { useSayLate } from "../late_refusal.ts";
import { focusUnplaced } from "../focus.ts";
import { refusalText } from "../../../lib/text/failure.ts";

/** How many rows one call retires. The directory bounds this too. Asking for
 * its whole allowance keeps the number of round trips down while leaving each
 * turn short. */
const batch = 256;

export function OperatorSweep(
	{ category, act, past, subject, effect, inventory, scopeReady }: {
		category: OperatorCategory;
		/** The act, in the words of this inventory: "Release", "Disconnect". */
		act: string;
		/** The same act, done: "Released", "Disconnected". Written out rather
		 * than suffixed, because "Disconnectd" is what suffixing gives. */
		past: string;
		/** What the rows are, plural: "references", "peer sessions". */
		subject: Counted;
		/** What retiring one of these costs, said once in the question. */
		effect: string;
		inventory: RoomsOperatorState;
		scopeReady: boolean;
	},
) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const [plan, setPlan] = useState<OperatorSweepPlan | null>(null);
	const [running, setRunning] = useState(false);
	const [done, setDone] = useState(0);
	const [left, setLeft] = useState<number | null>(null);
	const [why, setWhy] = useState("");
	const [said, setSaid] = useState("");
	const stopped = useRef(false);
	const [stopping, setStopping] = useState(false);
	const sayLate = useSayLate();
	const action = sweepAction(act, subject);
	const { selection, search, referenceKind } = inventory;
	const total = inventory.totals[category];
	const narrowing = narrowed(category, inventory);
	// A new search is a new question, so the last one's answer goes with it.
	useEffect(() => {
		setPlan(null);
		setSaid("");
		setWhy("");
	}, [selection, search, referenceKind]);
	useLayoutEffect(() => () => {
		stopped.current = true;
	}, []);

	// What a sweep said outlives the rows it took: finishing one empties the
	// inventory it swept, and a control that disappears at the moment it
	// succeeds is an act with no answer.
	useEffect(() => {
		if (!scopeReady) setPlan(null);
	}, [scopeReady]);
	// A search being typed holds the control in its place, so nothing below it
	// moves with each letter.
	const canStart = narrowing && total > 0;
	// A question about rows that are gone goes with them, so rows that come
	// back later are not asked about unprompted.
	useEffect(() => {
		if (!canStart) setPlan(null);
	}, [canStart]);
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
		else (answer.current ?? document.getElementById(`operatorSweepAsk-${category}`))?.focus();
	}, [running, category]);
	if (!canStart && said === "" && why === "" && !running) {
		return null;
	}

	const sweep = async (confirmed: OperatorSweepPlan) => {
		if (!scopeReady || !activity.beginSweep()) return;
		stopped.current = false;
		setStopping(false);
		setRunning(true);
		setPlan(null);
		setWhy("");
		setSaid("");
		setDone(0);
		setLeft(null);
		let retired = 0;
		let remaining = 0;
		let firstRefusal = "";
		const refused = (why: string) => {
			setWhy(sweepRefused(why, past, retired, subject));
			sayLate(why, (refusal) => sweepRefused(refusal, past, retired, subject));
		};
		try {
			while (!stopped.current) {
				const answer = await confirmed.retireBatch(batch);
				if (typeof answer === "string") {
					firstRefusal ||= answer;
					break;
				}
				retired += answer.retired;
				setDone(retired);
				remaining = answer.remaining;
				setLeft(remaining);
				if (answer.refused !== "" && firstRefusal === "") firstRefusal = answer.refused;
				if (answer.remaining === 0) break;
				if (answer.retired === 0) {
					firstRefusal ||= operatorSweepNoProgress;
					break;
				}
			}
			setRunning(false);
			if (firstRefusal !== "") {
				refused(firstRefusal);
			} else if (stopped.current && remaining > 0) {
				setSaid(sweepStopped(past, retired, subject));
				sayLate(sweepLeft(past, retired, subject, remaining), (why) => why);
			} else {
				setSaid(sweepDone(past, retired, subject));
			}
			await confirmed.refresh();
		} catch (error) {
			refused(refusalText(error));
		} finally {
			setRunning(false);
			activity.endSweep();
		}
	};

	return (
		<>
			{scopeReady && plan != null && !activity.sweeping
				? (
					<Confirm
						id={`operatorSweep-${category}`}
						label={action}
						say={sweepConfirmation(plan.search, plan.referenceKind, total, subject, effect)}
						keep={opsSweepKeep}
						commit={action}
						commitId={`operatorSweepGo-${category}`}
						waiting={activity.reading}
						onKeep={() => {
							setWhy("");
							setPlan(null);
						}}
						onCommit={() => void sweep(plan)}
					/>
				)
				: !running && !canStart
				? null
				: (
					<div className="actions">
						{running
							? (
								<>
									<span className="ops-sweep-progress" role="status">
										{sweepProgress(past, done, left)}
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
											setStopping(true);
										}}
									>
										{sweepStop}
									</Button>
								</>
							)
							: (
								<Button
									id={`operatorSweepAsk-${category}`}
									type="button"
									variant="quiet"
									busy={activity.reading}
									// Held in place while another act runs, so the page does not move.
									disabled={!scopeReady || activity.sweeping}
									onClick={() => {
										const next = session.prepareOperatorSweep(category, inventory);
										setWhy("");
										setSaid("");
										if (typeof next === "string") setWhy(next);
										else setPlan(next);
									}}
								>
									{asking(action)}
								</Button>
							)}
					</div>
				)}
			{((said !== "" && !running) || why !== "") && (
				<div ref={answer} tabIndex={-1}>
					{said !== "" && !running && <Said kind="success">{said}</Said>}
					{why !== "" && <Said kind="failure">{why}</Said>}
				</div>
			)}
		</>
	);
}
