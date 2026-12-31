// What an operator reads beside a room: who is in it, or how long an empty private room has left.
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assertEquals } from "../../support/assert.ts";
import { textOf } from "../../support/markup.ts";
import type { StewardshipView } from "../../../web/ui/state/operations/capabilities.ts";
import { RoomOccupancy } from "../../../web/ui/operations/RoomOccupancy.tsx";

const row: StewardshipView = {
	name: "den",
	label: "den",
	visibility: "private",
	version: "1",
	stewardLink: null,
	managerLink: null,
	bridged: false,
	members: 0,
	expiresAt: null,
};
const said = (over: Partial<StewardshipView>) =>
	textOf(renderToStaticMarkup(h(RoomOccupancy, { row: { ...row, ...over } })));

Deno.test("an empty private room says how long it has left", () => {
	assertEquals(said({}), "Empty");
	assertEquals(said({ members: 2 }), "2 members");
	const now = Date.now;
	Date.now = () => 1_000;
	try {
		assertEquals(said({ expiresAt: 273_000 }), "Empty, deleted in 4:32");
		assertEquals(said({ expiresAt: 5_500 }), "Empty, deleted in 0:05");
		assertEquals(said({ expiresAt: 900 }), "Empty, being deleted");
	} finally {
		Date.now = now;
	}
});
