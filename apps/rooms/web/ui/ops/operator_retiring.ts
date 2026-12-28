// The operator's acts on many rows: all that a search or a filter leaves, and
// the ones a reader ticked. The directory takes either a batch at a time.

import type { OperatorRetireBatch } from "../../../lib/operator.ts";
import { narrowed, type OperatorCategory } from "../../../lib/operator_vocabulary.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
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

/** A blocked batch stops the run and its failure takes precedence over any
 * earlier refusal of a particular row. */
interface OperatorSweepStep extends OperatorRetireBatch {
	next: "continue" | "done" | "blocked";
}

export interface OperatorSweepPlan {
	/** Retire up to `limit` more rows, or answer why the run is over with no
	 * count of what this batch did. */
	retireBatch(limit: number): Promise<OperatorSweepStep | string>;
	refresh(): Promise<void>;
}

/** A receipt names a completed effect. Never start another one on the
 * strength of a count the request could not have produced. */
function receipt(value: unknown, limit: number): OperatorRetireBatch {
	if (
		value == null || typeof value !== "object" ||
		!("retired" in value) || typeof value.retired !== "number" ||
		!("remaining" in value) || typeof value.remaining !== "number" ||
		!("refused" in value) || typeof value.refused !== "string" ||
		!Number.isSafeInteger(value.retired) || value.retired < 0 || value.retired > limit ||
		!Number.isSafeInteger(value.remaining) || value.remaining < 0
	) throw new LocalRefusal("change-unconfirmed");
	return { retired: value.retired, remaining: value.remaining, refused: value.refused };
}

/** A run over `inventory`, each batch asked of the link it was drawn for. */
function plan(
	reach: OperatorReach,
	inventory: OperatorInventoryScope,
	batch: (send: ReturnType<OperatorReach["hold"]>, limit: number) => Promise<OperatorSweepStep>,
): OperatorSweepPlan | string {
	const moved = () => reach.selection() !== inventory.selection;
	if (moved()) return operatorSweepSelectionChanged;
	const send = reach.hold();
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
		const answer = receipt(await send("retireMatching", [category, search, String(limit), filter]), limit);
		if (answer.retired > 0 || answer.remaining === 0) {
			return { ...answer, next: answer.remaining > 0 ? "continue" : "done" };
		}
		// Another batch would meet the same rows.
		return { ...answer, refused: answer.refused || operatorSweepNoProgress, next: "blocked" };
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
		const answer = await send("retireChosen", [category, JSON.stringify(batch)]);
		const { retired, remaining: untried, refused } = receipt(answer, batch.length);
		if (retired + untried > batch.length || refused === "" && retired !== batch.length) {
			throw new LocalRefusal("change-unconfirmed");
		}
		next += batch.length;
		remaining -= retired;
		// A refusal with every row gone means cleanup failed after commit.
		// Rooms travel singly, so a different row cannot mask that failure.
		const blocked = untried > 0 || retired === batch.length && refused !== "";
		return { retired, remaining, refused, next: blocked ? "blocked" : next < rows.length ? "continue" : "done" };
	});
}
