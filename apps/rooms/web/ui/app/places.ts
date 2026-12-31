// Puts a room, a directory or the join card on screen, for an address or a
// control that names one.
import type { DirId } from "../rust/directory_id.ts";
import * as state from "../state/all.ts";
import { actAddress } from "../state/rooms/directory_address.ts";
import type { RoomsTabParts } from "../session/tab.ts";
import type { Reach } from "../state/joining/intent.ts";
import type { SessionActs } from "../session/acts.ts";
import { openedWhileTyping } from "../../../lib/text/page.ts";

/** Pick a room a cold address names, once there is a nickname to enter it
 * with. The session owner handles the selection. Answers false when there is
 * not, and files nothing: the caller says where the reader landed instead, and
 * the card's own route reads that address and files the act. One route files
 * acts, so an address and the card under it cannot say two different things. */
export function showRoom(
	tab: RoomsTabParts,
	acts: SessionActs,
	dir: DirId,
	name: string,
): boolean {
	const existing = state.existingRoom(tab.store.get(), dir, name);
	if (existing == null && state.requestedDirNick(tab.store, dir) === "") return false;
	acts.pickRoom(dir, name, existing?.key);
	return true;
}

export function reachFor(tab: RoomsTabParts, act: Reach): void {
	tab.session?.openings.dismiss();
	// The card is all that opens. On a phone a press steps back from the list
	// screen to the conversation column the card fills; on a wide layout the
	// rail is a column beside it and closing it would take the rooms away at the
	// moment the reader most wants to see which ones they have.
	state.showJoinFor(tab.store, { ...act, address: act.address && actAddress(tab.store, act.address) });
}

/** Put a directory on the page, as an address does. Settings and the cards that
 * are not the open conversation's stay open over it. */
export function selectDirectory(tab: RoomsTabParts, dir: DirId): void {
	const store = tab.store;
	if (!store.get().dirs.has(dir)) return;
	tab.session?.openings.dismiss();
	const conv = state.ensureDirectory(store, dir);
	state.switchTo(store, conv.key);
	state.closeLayer(store, "conversation");
}

/** Go to a directory from a control, which may sit on any of them. */
export function showDirectory(tab: RoomsTabParts, dir: DirId): void {
	const store = tab.store;
	if (!store.get().dirs.has(dir)) return;
	selectDirectory(tab, dir);
	state.closeLayers(store);
}

/** Called as a press starts to open a conversation. What it returns is called
 * once that is ready, and says whether the reader has begun typing on the page
 * since. The page then keeps their words, calls `kept`, and says in a notice
 * where to look. */
export function keepsTyped(
	tab: Pick<RoomsTabParts, "store" | "unsavedForms">,
	kept: () => void = () => {},
): () => boolean {
	const typed = tab.unsavedForms.since();
	const written = state.writtenSince(tab.store);
	return () => {
		if (!typed() && !written()) return false;
		state.toast(tab.store, "success", openedWhileTyping);
		kept();
		return true;
	};
}
