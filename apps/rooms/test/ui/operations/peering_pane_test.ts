// A room this session published says when the directory isn't listing it.
import "../../support/match_media.ts";
import { createElement } from "react";
import { MemoryRouter } from "react-router";
import { assertEquals } from "../../support/assert.ts";
import { drawnWith } from "../../support/session_markup.ts";
import { fakeHandle } from "../../support/attached_link.ts";
import type { RoomsSession } from "../../../web/ui/session/session.ts";
import { type SessionActs, SessionActsProvider } from "../../../web/ui/session/acts.ts";
import type { PeeringState } from "../../../web/ui/state/operations/capabilities.ts";
import { PeeringPane } from "../../../web/ui/operations/Peering.tsx";
import { peeringFailed, peeringRevokeAsk } from "../../../lib/text/peering.ts";

Deno.test("a listing that failed says so and its Revoke asks nothing first", () => {
	const row = { id: "row", name: "annex", source: "elsewhere" };
	const drawn = (phase: PeeringState["publications"][number]["phase"]) => {
		const html = drawnWith(
			fakeHandle<RoomsSession>({}),
			createElement(
				SessionActsProvider,
				{ value: fakeHandle<SessionActs>({}) },
				createElement(
					MemoryRouter,
					null,
					createElement(PeeringPane, { state: { publications: [{ ...row, phase }] } }),
				),
			),
		);
		return { failed: html.includes(peeringFailed), asks: html.includes(peeringRevokeAsk) };
	};
	assertEquals(drawn("live"), { failed: false, asks: true });
	assertEquals(drawn("failed"), { failed: true, asks: false });
	assertEquals(drawn("publishing"), { failed: false, asks: false });
});
