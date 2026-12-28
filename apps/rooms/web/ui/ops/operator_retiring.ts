// The operator's acts on many rows: all that a search or a filter leaves, and
// the ones a reader ticked. The directory takes either a batch at a time.

import type { OperatorRetireBatch } from "../../../lib/operator.ts";
import { narrowed, type OperatorCategory } from "../../../lib/operator_vocabulary.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import {
	operatorSweepFilterRequired,
	operatorSweepNoProgress,
	operatorSweepSelectionChanged,
	operatorSweepUnsure,
} from "../../../lib/text/operator.ts";
import type { OperatorReach } from "../controller/session.ts";
import { mayHaveCommitted } from "../session/managed/operation.ts";
import type { OperatorInventoryScope } from "./capabilities.ts";
import type { ChoiceCategory } from "./operator_choice.ts";

/** What one batch did. `remaining` rows are still there, and `more` is whether
 * another batch would meet rows this run has not tried. */
interface OperatorSweepStep extends OperatorRetireBatch {
	more: boolean;
}

export interface OperatorSweepPlan {
	/** Retire up to `limit` more rows, or answer why the run is over with no
	 * count of what this batch did. */
	retireBatch(limit: number): Promise<OperatorSweepStep | string>;
	refresh(): Promise<void>;
}

type Send = (name: string, args: string[]) => Promise<OperatorRetireBatch>;

/** A run over `inventory`, each batch asked of the link it was drawn for. */
function plan(
	reach: OperatorReach,
	inventory: OperatorInventoryScope,
	batch: (send: Send, limit: number) => Promise<OperatorSweepStep>,
): OperatorSweepPlan | string {
	const moved = () => reach.selection() !== inventory.selection;
	if (moved()) return operatorSweepSelectionChanged;
	const ask = reach.hold();
	const send: Send = (name, args) => ask(name, args) as Promise<OperatorRetireBatch>;
	return {
		retireBatch: async (limit) => {
			if (moved()) return operatorSweepSelectionChanged;
			try {
				return await batch(send, limit);
			} catch (error) {
				const why = refusalText(error);
				return mayHaveCommitted(error) ? operatorSweepUnsure(why) : why;
			}
		},
		refresh: () => reach.refresh(inventory),
	};
}

/** Retires every row of `category` the inventory's search and filter keep. */
export function planSweep(
	reach: OperatorReach,
	category: OperatorCategory,
	inventory: OperatorInventoryScope,
): OperatorSweepPlan | string {
	if (!narrowed(category, inventory)) return operatorSweepFilterRequired;
	const { search, filter } = inventory;
	return plan(reach, inventory, async (send, limit) => {
		const answer = await send("retireMatching", [category, search, String(limit), filter]);
		if (answer.retired > 0 || answer.remaining === 0) return { ...answer, more: answer.remaining > 0 };
		// Another batch would meet the same rows.
		return { ...answer, refused: answer.refused || operatorSweepNoProgress, more: false };
	});
}

/** Retires the ticked `rows` of one list, each by what its own act is asked with. */
export function planChoice(
	reach: OperatorReach,
	category: ChoiceCategory,
	inventory: OperatorInventoryScope,
	rows: readonly (readonly string[])[],
): OperatorSweepPlan | string {
	// A removed room does not come back, so each goes by itself and Stop
	// ends the run after the one it is on.
	const single = category === "stewardships" || category === "rooms";
	let next = 0;
	let remaining = rows.length;
	return plan(reach, inventory, async (send, limit) => {
		const batch = rows.slice(next, next + (single ? 1 : limit));
		// Here the directory counts the rows it did not get to, which it
		// leaves when it could not do the act at all.
		const { retired, remaining: untried, refused } = await send("retireChosen", [
			category,
			JSON.stringify(batch),
		]);
		next += batch.length;
		remaining -= retired;
		return { retired, remaining, refused, more: untried === 0 && next < rows.length };
	});
}
