// What follows the tab for as long as it is open, from before a session exists.
import type { RoomsStore } from "../../state/store.ts";
import { refusePageScaling } from "../../behavior/gestures.ts";
import type { PageBuild } from "../../browser/served_build.ts";
import { refuseStrayFiles } from "../../chat/composer/files.ts";
import { bindGroundToConnections } from "../ground_link.ts";
import type { RoomsTab } from "../../session/tab.ts";
import { watchDrops } from "../../state/rooms/directory_drops.ts";
import { bindReloadToBuild, type BuildReload, pageReloadLoss } from "../../state/view/build_reload.ts";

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
	document.addEventListener("visibilitychange", onChange);
	return () => document.removeEventListener("visibilitychange", onChange);
}

/** End the page's session as the reader leaves the page. The browser may keep
 * the page and show it again on Back, by then without a session, so that page
 * loads afresh to open one. */
export function endWithPage(end: () => void, reload: () => void): void {
	addEventListener("pagehide", end, { once: true });
	addEventListener("pageshow", (event) => {
		if (event.persisted) reload();
	});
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

/** Returns what reloads the tab once its server serves another build, or null
 * on a page that names no build. */
export function watchTab(tab: RoomsTab, build: PageBuild | null): BuildReload | null {
	bindGroundToConnections(tab.store);
	watchDrops(tab.store);
	const reload = build == null ? null : bindReloadToBuild(tab.store, build, pageReloadLoss(tab));
	// The stylesheet refuses page scaling everywhere the root's `touch-action`
	// is honored. This is WebKit's half, which arrives as its own gesture events.
	refusePageScaling();
	refuseStrayFiles();
	bindTabVisibility(tab.store);
	bindNetwork(tab.store);
	return reload;
}
