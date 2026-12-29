// A room this session published says when the directory isn't listing it.
import "./support/match_media.ts";
import { createElement } from "react";
import { MemoryRouter } from "react-router";
import { assertEquals } from "./assert.ts";
import { drawnWith } from "./support/managed_markup.ts";
import { fakeHandle } from "./support/managed_link.ts";
import type { ManagedRoomsSession } from "../web/ui/session/managed/session.ts";
import { type RoomsSessionController, RoomsSessionProvider } from "../web/ui/controller/session.ts";
import type { PeeringState } from "../web/ui/ops/capabilities.ts";
import { PeeringPane } from "../web/ui/ops/Peering.tsx";
import { peeringFailed, peeringRevokeAsk } from "../lib/text/peering.ts";

Deno.test("a listing that failed says so and its Revoke asks nothing first", () => {
	const row = { id: "row", name: "annex", source: "elsewhere" };
	const drawn = (phase: PeeringState["publications"][number]["phase"]) => {
		const html = drawnWith(
			fakeHandle<ManagedRoomsSession>({}),
			createElement(
				RoomsSessionProvider,
				{ value: fakeHandle<RoomsSessionController>({}) },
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
