// What leaving a conversation would drop: the lines and drafts this page alone
// holds for it.
import type { DirId } from "../directory.ts";
import type { State } from "./projection.ts";
import { draftConv } from "./convs.ts";
import { heldHereAlone } from "./drafts.ts";

/** Whether this page alone holds something not sent to the conversation `key`. */
export function holdsUnsentIn(state: Pick<State, "histories" | "drafts">, key: string): boolean {
	return (state.histories.get(key) ?? []).some((line) => line.kind === "chat" && line.unsent != null) ||
		[...state.drafts].some(([held, draft]) => draftConv(held) === key && heldHereAlone(draft));
}

/** The same for every conversation on `dir`. */
export function holdsUnsentOn(state: Pick<State, "convs" | "histories" | "drafts">, dir: DirId): boolean {
	return [...state.convs.values()].some((conv) => conv.dir === dir && holdsUnsentIn(state, conv.key));
}
