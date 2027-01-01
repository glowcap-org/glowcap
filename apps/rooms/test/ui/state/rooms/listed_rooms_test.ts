// `/link <room>` completes from the rooms this tab holds on one directory.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import "../../../support/browser_application.ts";
import { assertEquals } from "../../../support/assert.ts";

const state = await import("../../../../web/ui/state/all.ts");
const store = new state.RoomsStore();
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { privateRoomPolicy } = await import("../../../../web/ui/state/rooms/room_policy.ts");

Deno.test("/link names only the listed rooms this tab holds on the directory", () => {
	const dir = dirId("listed-dir");
	const elsewhere = dirId("listed-elsewhere");
	const listed = state.ensureRoom(store, dir, "lobby", { persistId: "conv-listed" });
	const hidden = state.ensureRoom(store, dir, "~0001", {
		persistId: "conv-private",
		policy: privateRoomPolicy(),
	});
	const other = state.ensureRoom(store, elsewhere, "lobby", { persistId: "conv-other" });
	assertEquals(state.listedRoomsOn(store.get().convs, dir).map((room) => room.id), ["lobby"]);
	for (const room of [listed, hidden, other]) state.forgetConv(store, room.key);
});
