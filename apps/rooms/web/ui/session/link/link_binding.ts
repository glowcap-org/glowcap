// Wires the page's foreground and network facts to its link to the session.
import type { AttachedLink } from "./link.ts";
import type { RoomsStore } from "../../state/store.ts";

/** Tell `link` when the page is seen, returns to the foreground, or gains or
 * loses a network. Each return or network gain wakes it, which probes a live
 * link and dials a lost one now. Returns the stop, which the page calls when
 * its session closes. */
export function bindLinkToPage(store: RoomsStore, link: AttachedLink): () => void {
	let { visible, returns, online } = store.get();
	link.visibility(visible);
	link.connectivity(online);
	return store.subscribe(() => {
		const now = store.get();
		const seen = now.visible !== visible;
		visible = now.visible;
		link.visibility(visible);
		if (now.online !== online) {
			online = now.online;
			link.connectivity(online);
		}
		// A return that changed what is seen already woke the link.
		if (now.returns !== returns) {
			returns = now.returns;
			if (visible && !seen) link.wake();
		}
	});
}
