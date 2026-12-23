// The operations namespace's address logic, drawn by nothing.
//
// /ops lands on the remembered held pane when it is held, else the first held
// one, with nothing held it stays, and the surface is the asks. Arriving asks
// every capability again, and standing on a held pane remembers it. The panes
// themselves load with `OpsMain` when the content cell stands here.

import * as store from "../store.ts";
import { useEffect } from "react";
import { useNavigate, useParams } from "react-router";
import { useShallow } from "zustand/react/shallow";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { OPERATIONS_CAPABILITIES } from "../application_data.ts";
import { opsAddress, opsPlaceOf, paneCapsHeld, paneForCap } from "./panes.ts";

export function OpsRoute() {
	const browser = useRoomsBrowser();
	const session = useRoomsSession();
	const projection = useRoomsProjection();
	const s = useRoomsState(useShallow((state) => ({
		opsHeld: state.opsHeld,
		opsPane: state.opsPane,
		opsSelections: state.opsSelections,
	})));
	const navigate = useNavigate();
	const { pane: segment, page: word } = useParams();
	// Standing on operations means looking at the server, not a room: the
	// selection clears, the rail marks nothing, and any later pick is a
	// transition the router's mirror answers by leaving the namespace. Settings
	// can open a room's card over a pane, and the card goes with that pane.
	useEffect(() => {
		if (projection.get().activeKey !== null) store.clearConv(projection);
	}, [projection, segment, word]);
	const held = s.opsHeld;
	const place = segment === undefined ? null : opsPlaceOf(segment, word ?? null);
	const pane = place?.pane ?? null;
	const page = place?.page;
	const heldCaps = OPERATIONS_CAPABILITIES.filter((c) => held[c]);
	const heldKey = heldCaps.join(",");
	const paneCaps = pane === null ? [] : paneCapsHeld(pane, held);
	const paneKey = paneCaps.map((cap) => `${cap}:${s.opsSelections[cap] ?? ""}`).join(",");

	useEffect(() => {
		if (segment !== undefined) return;
		const remembered = held[s.opsPane] ? s.opsPane : undefined;
		const landing = remembered ?? heldCaps[0];
		if (landing !== undefined) navigate(opsAddress(paneForCap(landing)), { replace: true });
		// heldKey stands in for the array it derives from.
		// eslint-disable-next-line react-hooks/exhaustive-deps
	}, [segment, heldKey, s.opsPane, navigate]);

	// A capability's own word still answers, so an address from before the
	// directory pane lands on the pane that draws it rather than nowhere.
	useEffect(() => {
		if (segment === undefined || pane === null || pane.path === segment) return;
		navigate(opsAddress(pane, page), { replace: true });
	}, [segment, pane, page, navigate]);

	useEffect(() => {
		if (paneCaps.length === 0) return;
		browser.setOpsPane(paneCaps[0]);
		for (const cap of paneCaps) {
			// tolerant: the refusal is kept, and said beside the Refresh of the page that lists what was read.
			void session.refreshOpsCap(cap).catch(() => {});
		}
		// paneKey stands in for the array it derives from.
		// eslint-disable-next-line react-hooks/exhaustive-deps
	}, [browser, paneKey, session]);

	return null;
}
