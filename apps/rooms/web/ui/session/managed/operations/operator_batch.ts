// The managed operator command and its receipt share the batch bound.
import type { OperatorRetireBatch } from "../../../../../lib/operator_vocabulary.ts";
import { LocalRefusal } from "../../../../../lib/text/failure.ts";
import type { OperatorBatch } from "../../../controller/session.ts";

export async function retireBatch(
	ask: OperatorBatch,
	send: (name: string, args: string[]) => Promise<unknown>,
): Promise<OperatorRetireBatch> {
	if ("rows" in ask) {
		const answer = await send("retireChosen", [ask.category, JSON.stringify(ask.rows)]);
		const count = ask.rows.length;
		const batch = receipt(answer, count);
		// Here remaining counts the rows the directory did not reach.
		if (batch.retired + batch.remaining > count || batch.refused === "" && batch.retired !== count) {
			throw new LocalRefusal("change-unconfirmed");
		}
		return batch;
	}
	const { category, search, limit, filter } = ask;
	return receipt(await send("retireMatching", [category, search, String(limit), filter]), limit);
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
