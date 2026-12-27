/** The page publishes these values as React mounts each part of the viewer.
 * Browser probes use the same types as the components that supply them. */
import type { Engine } from "./engine/engine.ts";
import type { SelectionState } from "./interactions/selection-store.ts";
import type { TimelineView } from "./ui/Timeline/state.ts";
import type { ViewerInspection, ViewerViewport } from "./inspection-view.ts";

interface Inspection extends ViewerInspection {
	engine?: Engine | null;
	selection?: SelectionState;
	timelineView?: TimelineView;
	lastEffects?: string[];
}

declare global {
	var __ocv: Inspection | undefined;
	var __ocvViewport: ViewerViewport | undefined;
}

export function inspection(): Inspection {
	return globalThis.__ocv ??= {};
}
