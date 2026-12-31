// A live room generation owns its line numbers. Retained text survives a room
// ending. Those mutation names do not, because the next generation starts its
// counter at one again.

/// <reference lib="dom" />

import "../../support/match_media.ts";
import { assertEquals } from "../../support/assert.ts";

const state = await import("../../../web/ui/state/all.ts");
const store = new state.RoomsStore();
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");

Deno.test("a retired room generation cannot retarget a reused line number", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "generation", { persistId: "generation" });
	const oldLine = { ...state.chatItem(store, "alice", "old generation", false), lineId: 1 };
	state.deliver(store, room.key, oldLine);
	state.retireRoomLineIds(store, room.key);
	const newLine = { ...state.chatItem(store, "alice", "new generation", false), lineId: 1 };
	state.deliver(store, room.key, newLine);
	const named = state.lineByLineId(state.historyOf(store, room.key), 1);
	assertEquals(named?.id, newLine.id);
	state.updateItem(store, room.key, newLine.id, { text: "new generation edited", edited: true });

	const history = state.historyOf(store, room.key);
	const oldAfter = history.find((item) => item.id === oldLine.id);
	const newAfter = history.find((item) => item.id === newLine.id);
	assertEquals(oldAfter?.kind === "chat" ? oldAfter.text : null, "old generation");
	assertEquals(newAfter?.kind === "chat" ? [newAfter.text, newAfter.edited] : null, [
		"new generation edited",
		true,
	]);
	state.forgetConv(store, room.key);
});
