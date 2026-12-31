// A private-room address waits for a restored room to state its policy, and
// stops waiting once the room will not answer. Without the bound, a reload on
// the address of a room that is gone renders nothing. A lost directory is not
// that bound: the session dials it again, and a reload during a server restart
// would otherwise leave the reader's private room for the join card.

/// <reference lib="dom" />

import "../support/match_media.ts";
import { assertEquals } from "../assert.ts";

const store = await import("../../web/ui/store.ts");
const { dirId } = await import("../../web/ui/rooms/directory.ts");

function restored(name: string) {
	const projection = new store.PageProjection();
	const dir = dirId("policy-dir");
	store.openDir(projection, dir, "policy-dir");
	store.patchDir(projection, dir, { session: "connected" });
	const room = store.ensureRoom(projection, dir, name, {
		persistId: "conv-" + name,
		policy: { visibility: "listed", entry: "open", speaking: "open" },
	});
	return { projection, dir, key: room.key };
}

Deno.test("a restored room waits for its policy while its directory can answer", () => {
	const { projection } = restored("#quiet");
	assertEquals(store.roomPolicyPending(projection.get(), "#quiet"), true);
	assertEquals(store.roomPolicyPending(projection.get(), "#other"), false);
});

Deno.test("a stated policy ends the wait", () => {
	const { projection, key } = restored("#quiet");
	const conv = store.getConv(projection, key);
	if (conv?.type !== "room") throw new Error("room fixture");
	store.setRoomPolicy(projection, key, conv.policy);
	assertEquals(store.roomPolicyPending(projection.get(), "#quiet"), false);
});

Deno.test("an unavailable room ends the wait", () => {
	const { projection, key } = restored("#gone");
	store.setRoomMembership(projection, key, { state: "unavailable", issue: "The room is gone." });
	assertEquals(store.roomPolicyPending(projection.get(), "#gone"), false);
});

Deno.test("a directory that lost its connection keeps the wait", () => {
	const { projection, dir } = restored("#far");
	store.patchDir(projection, dir, { session: "disconnected" });
	assertEquals(store.roomPolicyPending(projection.get(), "#far"), true);
});
