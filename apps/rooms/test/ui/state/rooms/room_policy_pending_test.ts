// A private-room address waits for a restored room to state its policy, and
// stops waiting once the room will not answer. Without the bound, a reload on
// the address of a room that is gone renders nothing. A lost directory is not
// that bound: the session dials it again, and a reload during a server restart
// would otherwise leave the reader's private room for the join card.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import { assertEquals } from "../../../support/assert.ts";

const state = await import("../../../../web/ui/state/all.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");

function restored(name: string) {
	const store = new state.RoomsStore();
	const dir = dirId("policy-dir");
	state.openDir(store, dir, "policy-dir");
	state.patchDir(store, dir, { session: "connected" });
	const room = state.ensureRoom(store, dir, name, {
		persistId: "conv-" + name,
		policy: { visibility: "listed", entry: "open", speaking: "open" },
	});
	return { store, dir, key: room.key };
}

Deno.test("a restored room waits for its policy while its directory can answer", () => {
	const { store } = restored("#quiet");
	assertEquals(state.roomPolicyPending(store.get(), "#quiet"), true);
	assertEquals(state.roomPolicyPending(store.get(), "#other"), false);
});

Deno.test("a stated policy ends the wait", () => {
	const { store, key } = restored("#quiet");
	const conv = state.getConv(store, key);
	if (conv?.type !== "room") throw new Error("room fixture");
	state.setRoomPolicy(store, key, conv.policy);
	assertEquals(state.roomPolicyPending(store.get(), "#quiet"), false);
});

Deno.test("an unavailable room ends the wait", () => {
	const { store, key } = restored("#gone");
	state.setRoomMembership(store, key, { state: "unavailable", issue: "The room is gone." });
	assertEquals(state.roomPolicyPending(store.get(), "#gone"), false);
});

Deno.test("a directory that lost its connection keeps the wait", () => {
	const { store, dir } = restored("#far");
	state.patchDir(store, dir, { session: "disconnected" });
	assertEquals(state.roomPolicyPending(store.get(), "#far"), true);
});
