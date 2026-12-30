// When a line can go in a direct conversation, and when it would reach nobody
// or somebody else.
import "../support/match_media.ts";
import { assertEquals } from "../assert.ts";
import { registrationId } from "../support/registration.ts";
import type { DmConv } from "../../web/ui/conversation.ts";
import { dirId } from "../../web/ui/directory.ts";
import { openDir, setDmable } from "../../web/ui/store/dirs.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { mayWrite } from "../../web/ui/store/writing.ts";

const home = dirId("127.0.0.1:1");
const peer = registrationId(7);
const live: DmConv = {
	type: "dm",
	id: "Bo",
	persistId: "dm-bo",
	key: "dm:bo",
	dir: home,
	peerRegistrationId: peer,
	line: { state: "live" },
};

/** Whether a line can go to `conv`, with bo's name held by `holder`. */
function writes(conv: DmConv, holder = peer, opening = false, permitted = true): boolean {
	const projection = new PageProjection();
	try {
		openDir(projection, home, "127.0.0.1:1");
		setDmable(projection, home, "Bo", holder, true);
		projection.set({
			managedAccess: {
				status: "active",
				effective: { permissions: permitted ? ["interactWorkspace"] : ["observeWorkspace"] },
			},
		});
		const target = { kind: "direct", directory: home, peer: "Bo" } as const;
		if (opening) projection.set({ opening: new Map([[null, { target }]]) });
		return mayWrite(projection.get(), conv);
	} finally {
		projection.dispose();
	}
}

Deno.test("a direct line takes a message only while it is live and still reaches the same person", () => {
	assertEquals(writes(live), true);
	assertEquals(writes({ ...live, line: { state: "closed" } }), false, "it ended");
	assertEquals(writes(live, peer, true), false, "it is being opened again");
	assertEquals(writes(live, registrationId(8)), false, "somebody else has the name now");
	assertEquals(writes(live, peer, false, false), false, "this link may only read");
});
