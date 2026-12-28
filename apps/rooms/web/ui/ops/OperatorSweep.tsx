// Retiring everything a search or a filter leaves in one list.
//
// Ticking rows acts on exactly the rows on the page. This acts on the match
// itself, so it is offered while more rows match than the page holds, and a
// list of thousands goes in a few calls (`operator_run.tsx`).

import { useEffect, useState } from "react";
import { type MatchingWords, opsSweepKeep, sweepConfirmation } from "../../../lib/text/operator.ts";
import { asking } from "../../../lib/text/ops.ts";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { useRoomsSession } from "../controller/session.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { type OperatorSweepPlan, planSweep } from "./operator_retiring.ts";
import { useOperatorRun } from "./operator_run.tsx";
import { narrowed } from "../../../lib/operator_vocabulary.ts";

export function OperatorSweep(
	{ category, words, inventory, scopeReady }: {
		category: OperatorCategory;
		words: MatchingWords;
		inventory: RoomsOperatorState;
		scopeReady: boolean;
	},
) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const askId = `operatorSweepAsk-${category}`;
	const run = useOperatorRun(words, askId);
	const [plan, setPlan] = useState<OperatorSweepPlan | null>(null);
	const { selection, search, filter } = inventory;
	const total = inventory.totals[category];
	const { clear } = run;
	// Another search or filter is a new question, so the last one's answer goes with it.
	useEffect(() => {
		setPlan(null);
		clear();
	}, [selection, search, filter]);
	// A search being typed holds the control in its place, so nothing below it
	// moves with each letter. A question about rows that are gone goes with
	// them, so rows that come back later are not asked about unprompted.
	const canStart = narrowed(category, inventory) && inventory.next[category] != null;
	useEffect(() => {
		if (!scopeReady || !canStart) setPlan(null);
	}, [scopeReady, canStart]);

	return (
		<>
			{canStart && scopeReady && plan != null && !activity.sweeping
				? (
					<Confirm
						id={`operatorSweep-${category}`}
						label={words.matching}
						say={sweepConfirmation(category, inventory, total, words.effect(total))}
						keep={opsSweepKeep}
						commit={words.matching}
						commitId={`operatorSweepGo-${category}`}
						waiting={activity.reading}
						onKeep={() => {
							clear();
							setPlan(null);
						}}
						onCommit={() => {
							setPlan(null);
							run.start(plan, total);
						}}
					/>
				)
				: (run.running || canStart) && (
					<div className="actions">
						{run.progress || (
							<Button
								id={askId}
								type="button"
								variant="quiet"
								// Held in place while another act runs, so the page does not move.
								disabled={!scopeReady || activity.sweeping || activity.reading}
								onClick={() => {
									const next = planSweep(session.operatorReach, category, inventory);
									clear();
									if (typeof next === "string") run.refuse(next);
									else setPlan(next);
								}}
							>
								{asking(words.matching)}
							</Button>
						)}
					</div>
				)}
			{run.answer}
		</>
	);
}
