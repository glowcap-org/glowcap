// The reader's own draft in a composer, and the one the session keeps of it.
import * as state from "../../state/all.ts";
import type { RoomsStore } from "../../state/store.ts";
import type { SessionDrafts } from "./drafts.ts";

/** Show `kept`, the draft the session keeps as `id`, in the composer at `key`,
 * unless a change or a command stands over it. Words there that the session
 * has yet to hear become its draft, or stand over the one it keeps. */
export function showOwnDraft(
	store: RoomsStore,
	drafts: Pick<SessionDrafts, "stage" | "sync">,
	id: string,
	key: string,
	kept: string,
): void {
	const draft = state.draftFor(store, key);
	if (state.standsOver(draft)) return;
	if (!draft.unkept) {
		if (draft.text !== kept) state.setDraft(store, kept, key);
		return;
	}
	if (kept === "") {
		drafts.stage(id, draft.text);
		drafts.sync(id);
	}
	state.draftKept(store, key, kept);
}
