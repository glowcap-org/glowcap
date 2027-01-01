// What the browser reports of this tab, kept in the state: whether it is being
// looked at, and whether there is a network.
import type { RoomsStore } from "../../state/store.ts";

/** Mirror whether this tab is being looked at into the page's store.
 *
 * Whether the tab is being looked at is a document fact, and the store holds it
 * as a field with one writer. That writer is here: this module is the seam
 * between the browser and the store, so the store itself never reads the page.
 * The first call syncs a tab that was opened in the background, and costs
 * nothing when it was not. */
export function bindTabVisibility(store: RoomsStore): () => void {
	store.noteVisibility(!document.hidden);
	const onChange = () => store.noteVisibility(!document.hidden);
	// A page restored from the back-forward cache never reported being hidden.
	const onShow = (event: PageTransitionEvent) => {
		if (event.persisted) store.noteReturn();
	};
	document.addEventListener("visibilitychange", onChange);
	addEventListener("pageshow", onShow);
	return () => {
		document.removeEventListener("visibilitychange", onChange);
		removeEventListener("pageshow", onShow);
	};
}

/** Mirror whether the device reports a network into the page's store. */
export function bindNetwork(store: RoomsStore): () => void {
	store.noteOnline(navigator.onLine);
	const online = () => store.noteOnline(true);
	const offline = () => store.noteOnline(false);
	addEventListener("online", online);
	addEventListener("offline", offline);
	return () => {
		removeEventListener("online", online);
		removeEventListener("offline", offline);
	};
}
