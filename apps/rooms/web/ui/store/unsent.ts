// What the reader has not sent in a conversation, as leaving it or losing it
// would drop.
import { holdsUnsentLine } from "../rooms/conversation.ts";
import type { DirId } from "../rooms/directory.ts";
import type { Draft } from "./projection.ts";
import type { State } from "./projection.ts";
import { draftConv } from "./convs.ts";
import { heldHereAlone, holdsWork } from "./drafts.ts";

type Unsent = Pick<State, "histories" | "drafts">;

function holds(state: Unsent, key: string, counts: (draft: Draft) => boolean): boolean {
	return holdsUnsentLine(state.histories.get(key) ?? []) ||
		[...state.drafts].some(([held, draft]) => draftConv(held) === key && counts(draft));
}

/** Whether this page alone holds something not sent to the conversation `key`. */
export function holdsUnsentIn(state: Unsent, key: string): boolean {
	return holds(state, key, heldHereAlone);
}

/** Whether leaving the conversation `key` drops something not sent there. The
 * session forgets the drafts it keeps for it, and a message still waiting its
 * turn is never sent. */
export function leavingDrops(state: Unsent & Pick<State, "waitingSends">, key: string): boolean {
	return holds(state, key, holdsWork) || [...state.waitingSends].some((waiting) => draftConv(waiting) === key);
}

/** The same for every conversation on `dir`. */
export function leavingDropsOn(
	state: Unsent & Pick<State, "waitingSends" | "convs">,
	dir: DirId,
): boolean {
	return [...state.convs.values()].some((conv) => conv.dir === dir && leavingDrops(state, conv.key));
}
