// The reader's own draft in a composer, and the one the session keeps of it.
import * as store from "../../../store.ts";
import type { PageProjection } from "../../../store/projection.ts";
import type { ManagedDrafts } from "./drafts.ts";

/** Show `kept`, the draft the session keeps as `id`, in the composer at `key`,
 * unless a change or a command stands over it. Words there that the session
 * has yet to hear become its draft, or stand over the one it keeps. */
export function showOwnDraft(
	projection: PageProjection,
	drafts: Pick<ManagedDrafts, "stage" | "sync">,
	id: string,
	key: string,
	kept: string,
): void {
	const draft = store.draftFor(projection, key);
	if (store.standsOver(draft)) return;
	if (!draft.unkept) {
		if (draft.text !== kept) store.setDraft(projection, kept, key);
		return;
	}
	if (kept === "") {
		drafts.stage(id, draft.text);
		drafts.sync(id);
	}
	store.draftKept(projection, key, kept);
}
