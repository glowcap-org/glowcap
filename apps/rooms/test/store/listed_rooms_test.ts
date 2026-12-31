// `/link <room>` completes from the rooms this tab holds on one directory.

/// <reference lib="dom" />

import "../support/match_media.ts";
import "../support/browser_application.ts";
import { assertEquals } from "../assert.ts";

const store = await import("../../web/ui/store.ts");
const projection = new store.PageProjection();
const { dirId } = await import("../../web/ui/rooms/directory.ts");
const { privateRoomPolicy } = await import("../../web/ui/rooms/room_policy.ts");

Deno.test("/link names only the listed rooms this tab holds on the directory", () => {
	const dir = dirId("listed-dir");
	const elsewhere = dirId("listed-elsewhere");
	const listed = store.ensureRoom(projection, dir, "lobby", { persistId: "conv-listed" });
	const hidden = store.ensureRoom(projection, dir, "~0001", {
		persistId: "conv-private",
		policy: privateRoomPolicy(),
	});
	const other = store.ensureRoom(projection, elsewhere, "lobby", { persistId: "conv-other" });
	assertEquals(store.listedRoomsOn(projection.get().convs, dir).map((room) => room.id), ["lobby"]);
	for (const room of [listed, hidden, other]) store.forgetConv(projection, room.key);
});
