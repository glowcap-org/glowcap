// The destinations under /ops, and which capabilities fill each one.
//
// A pane is an address, not a capability. Most are one of each, but the
// operator pane is two: inspecting what the directory holds and changing it
// are separately minted authorities over the same subject, and a reader who
// takes the second is not visiting somewhere else. So the pane opens when
// either is held and draws as much as this tab can reach. The operator
// capability then reads as a step up rather than a second page listing the
// same rooms.

import { invariant } from "../../../lib/invariant.ts";
import { type OpsHeld } from "./capabilities.ts";
import { OPERATIONS_CAPABILITIES, type OperationsCapability } from "../application_data.ts";
import {
	opsPaneIrc,
	opsPaneListeners,
	opsPaneOperator,
	opsPanePeering,
	opsPaneVisualizer,
} from "../../../lib/text/ops_catalog.ts";

export interface OpsPaneFace {
	/** The pane's own word: its DOM ids, and the capability the store
	 * remembers when this pane is the one being looked at. */
	id: string;
	/** The address segment under /ops. */
	path: string;
	/** The destination's name in pane navigation. */
	label: string;
	/** Holding any one of these opens the pane. */
	caps: readonly OperationsCapability[];
}

export const OPS_PANES: readonly OpsPaneFace[] = [
	{ id: "listeners", path: "admin-listeners", label: opsPaneListeners, caps: ["listeners"] },
	{ id: "operator", path: "operator", label: opsPaneOperator, caps: ["diagnostics", "operator"] },
	{ id: "irc", path: "irc", label: opsPaneIrc, caps: ["irc"] },
	{ id: "peering", path: "peering", label: opsPanePeering, caps: ["peering"] },
	{ id: "trace", path: "trace", label: opsPaneVisualizer, caps: ["trace"] },
];

/** The pane at an address segment: a pane's own path, or a capability's
 * word, so `/ops/diagnostics` answers with the operator pane that capability
 * fills rather than becoming a bookmark that leads nowhere. */
export function paneOf(segment: string): OpsPaneFace | null {
	for (const pane of OPS_PANES) if (pane.path === segment) return pane;
	for (const cap of OPERATIONS_CAPABILITIES) {
		if (cap !== segment) continue;
		for (const pane of OPS_PANES) if (pane.caps.includes(cap)) return pane;
	}
	return null;
}

/** The address a pane stands at.
 *
 * One builder, because four places were composing this by hand and a fifth was
 * about to: prose that points a reader at a pane and the navigation that takes
 * them there have to name the same path, and a segment renamed in the table
 * above should not leave a sentence pointing at nothing. Nobody holding a pane's
 * capability is required. An address arrived at cold draws the card that asks
 * for it, so the link remains useful to a reader who does not hold it yet. */
export function opsAddress(pane: OpsPaneFace): string {
	return `/ops/${pane.path}`;
}

/** The pane that draws a capability, for a landing that remembers one. */
export function paneForCap(cap: OperationsCapability): OpsPaneFace {
	for (const pane of OPS_PANES) if (pane.caps.includes(cap)) return pane;
	invariant(false, `no operations pane draws ${cap}`);
}

/** Every capability of this pane this tab holds, in the pane's own order. */
export function paneCapsHeld(pane: OpsPaneFace, held: OpsHeld): readonly OperationsCapability[] {
	return pane.caps.filter((cap) => held[cap]);
}
