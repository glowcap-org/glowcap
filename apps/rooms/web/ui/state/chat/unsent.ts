// What the reader has not sent in a conversation.
import { holdsUnsentLine } from "./conversation.ts";
import type { Draft, State } from "../store.ts";
import { draftConv } from "./convs.ts";
import { heldHereAlone } from "./drafts.ts";

export type Unsent = Pick<State, "histories" | "drafts">;

/** Whether `key` holds a line not sent, or a draft that `counts`. */
export function holdsUnsent(state: Unsent, key: string, counts: (draft: Draft) => boolean): boolean {
	return holdsUnsentLine(state.histories.get(key) ?? []) ||
		[...state.drafts].some(([held, draft]) => draftConv(held) === key && counts(draft));
}

/** Whether this page alone holds something not sent to the conversation `key`. */
export function holdsUnsentIn(state: Unsent, key: string): boolean {
	return holdsUnsent(state, key, heldHereAlone);
}
