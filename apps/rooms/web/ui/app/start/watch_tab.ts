// What follows the tab for as long as it is open, from before a session exists.
import { bindNetwork, bindTabVisibility } from "./tab_facts.ts";
import { refusePageScaling } from "../../behavior/gestures.ts";
import type { PageBuild } from "../../browser/served_build.ts";
import { refuseStrayFiles } from "../../composer/files.ts";
import { bindGroundToConnections } from "../../mycelium/link.ts";
import type { RoomsTabParts } from "../../session/tab.ts";
import { watchDrops } from "../../state/rooms/directory_drops.ts";
import { bindReloadToBuild, type BuildReload, pageReloadLoss } from "../../state/view/build_reload.ts";

/** Returns what reloads the tab once its server serves another build, or null
 * on a page that names no build. */
export function watchTab(tab: RoomsTabParts, build: PageBuild | null): BuildReload | null {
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
