// Which read answered the operator's lists. A read that the next one took
// over keeps nothing of its own, so whoever asked for those lists is answered
// by the read that took them, through every read that took them in turn.

import type { RoomsOperatorState } from "../../ops/capabilities.ts";

/** The lists an operator read asks for. */
export type OperatorAsk = Pick<RoomsOperatorState, "search" | "referenceKind"> & { selection: string | null };

/** How the read that answered some lists ended: its refusal, or null. */
export type OperatorAnswer = Promise<{ error: unknown } | null>;

interface Read extends OperatorAsk {
	answer: OperatorAnswer;
	/** Called with the read that took the lists from this one. */
	took(next: Read): void;
}

/** Answers, for each read in the order they start, how the lists it asked for
 * were answered. A read that ended before the next began answers by itself.
 * One taken over by a read of the same lists answers as that read does, as
 * soon as that read ends and whatever became of its own. A read of other
 * lists takes nothing over. */
export function operatorAnswers(): (ask: OperatorAsk, own: Promise<void>) => OperatorAnswer {
	let newest: Read | null = null;
	return (ask, own) => {
		let taker: Read | null = null;
		const taken = Promise.withResolvers<Read>();
		const mine: Read = {
			...ask,
			answer: Promise.race([
				own.then(() => null, (error: unknown) => ({ error })).then((refused) => taker?.answer ?? refused),
				taken.promise.then((next) => next.answer),
			]),
			took(next) {
				if (
					next.selection !== ask.selection || next.search !== ask.search ||
					next.referenceKind !== ask.referenceKind
				) return;
				taker = next;
				taken.resolve(next);
			},
		};
		newest?.took(mine);
		newest = mine;
		return mine.answer;
	};
}
