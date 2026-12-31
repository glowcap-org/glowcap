// What follows the tab for as long as it is open, from before a session exists.
import { refusePageScaling } from "../../behavior/gestures.ts";
import type { PageBuild } from "../../browser/served_build.ts";
import { refuseStrayFiles } from "../../composer/files.ts";
import { bindNetwork, bindTabVisibility } from "../../hooks.ts";
import { bindGroundToConnections } from "../../mycelium/link.ts";
import type { RoomsPageContext } from "../../page.ts";
import { watchDrops } from "../../rooms/directory_drops.ts";
import { bindReloadToBuild, type BuildReload, pageReloadLoss } from "../../store/build_reload.ts";

/** Returns what reloads the tab once its server serves another build, or null
 * on a page that names no build. */
export function watchTab(page: RoomsPageContext, build: PageBuild | null): BuildReload | null {
	bindGroundToConnections(page.projection);
	watchDrops(page.projection);
	const reload = build == null ? null : bindReloadToBuild(page.projection, build, pageReloadLoss(page));
	// The stylesheet refuses page scaling everywhere the root's `touch-action`
	// is honored. This is WebKit's half, which arrives as its own gesture events.
	refusePageScaling();
	refuseStrayFiles();
	bindTabVisibility(page.projection);
	bindNetwork(page.projection);
	return reload;
}
