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
	operatorSweepNoProgress,
	opsSweepKeep,
	sweepAction,
	sweepConfirmation,
	sweepDone,
	sweepLeft,
	sweepRefused,
	sweepStopped,
} from "../../../lib/text/ops.ts";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import { operatorSearchHasWords } from "../../../lib/operator_vocabulary.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { type OperatorSweepPlan, useRoomsSession } from "../controller/session.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { useSayLate } from "../late_refusal.ts";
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
		subject: string;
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
	const sayLate = useSayLate();
	const action = sweepAction(act, subject);
	const { selection, search, referenceKind } = inventory;
	const total = inventory.totals[category];
	const narrowing = operatorSearchHasWords(search) || (category === "references" && referenceKind != null);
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
	const canStart = scopeReady && narrowing && total > 0;
	if (!canStart && said === "" && why === "" && !running) {
		return null;
	}

	const sweep = async (confirmed: OperatorSweepPlan) => {
		if (!scopeReady || !activity.beginSweep()) return;
		stopped.current = false;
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
			{scopeReady && plan != null && !activity.sweeping && !activity.reading
				? (
					<Confirm
						id={`operatorSweep-${category}`}
						label={action}
						say={sweepConfirmation(plan.search, plan.referenceKind, subject, effect)}
						keep={opsSweepKeep}
						commit={action}
						commitId={`operatorSweepGo-${category}`}
						onKeep={() => {
							setWhy("");
							setPlan(null);
						}}
						onCommit={() => void sweep(plan)}
					/>
				)
				: !running && (!canStart || activity.sweeping || activity.reading)
				? null
				: (
					<div className="actions">
						{running
							? (
								<>
									<span className="ops-sweep-progress" role="status">
										{past} {done}
										{left === null ? "" : `, ${left} left`}
									</span>
									<Button
										type="button"
										variant="danger"
										onClick={() => {
											stopped.current = true;
										}}
									>
										Stop
									</Button>
								</>
							)
							: (
								<Button
									id={`operatorSweepAsk-${category}`}
									type="button"
									variant="quiet"
									onClick={() => {
										const next = session.prepareOperatorSweep(category, inventory);
										setWhy("");
										setSaid("");
										if (typeof next === "string") setWhy(next);
										else setPlan(next);
									}}
								>
									{action}…
								</Button>
							)}
					</div>
				)}
			{said !== "" && !running && <Said kind="success">{said}</Said>}
			{why !== "" && <Said kind="failure">{why}</Said>}
		</>
	);
}
