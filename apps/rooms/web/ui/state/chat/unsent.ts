// What leaving a conversation would lose: what the reader has not sent in it,
// and a room that ends with the last person in it.
import type { DirId } from "../../rust/directory_id.ts";
import { holdsUnsentLine, peopleHere } from "./conversation.ts";
import type { Draft, State } from "../store.ts";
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

/** Whether leaving the conversation `key` ends it for good. A room is deleted
 * once nobody is in it, `soon` when somebody who lost their connection may
 * still come back to it, and `now` when nobody can. A public room the reader
 * does not manage is one anybody makes again by its name, so it is not said. */
export function leavingDeletes(state: Pick<State, "convs" | "members">, key: string): "now" | "soon" | null {
	const conv = state.convs.get(key);
	if (conv?.type !== "room" || conv.membership.state !== "joined") return null;
	if (!conv.held && conv.managerToken == null) return null;
	const members = state.members.get(key);
	// Until its roster arrives, nothing says the room is empty.
	if (members == null || peopleHere(conv, members) > 1) return null;
	return [...members.values()].some((member) => !member.online) ? "soon" : "now";
}

/** Whether the reader is asked before they leave the conversation `key`. */
export function leavingAsks(
	state: Unsent & Pick<State, "waitingSends" | "convs" | "members">,
	key: string,
): boolean {
	return leavingDrops(state, key) || leavingDeletes(state, key) !== null;
}

/** `leavingDrops` for every conversation on `dir`. */
export function leavingDropsOn(
	state: Unsent & Pick<State, "waitingSends" | "convs">,
	dir: DirId,
): boolean {
	return [...state.convs.values()].some((conv) => conv.dir === dir && leavingDrops(state, conv.key));
}

/** Whether leaving `dir` deletes a room nobody else is in. */
export function leavingDeletesOn(state: Pick<State, "convs" | "members">, dir: DirId): boolean {
	return [...state.convs.values()].some((conv) => conv.dir === dir && leavingDeletes(state, conv.key) !== null);
}
