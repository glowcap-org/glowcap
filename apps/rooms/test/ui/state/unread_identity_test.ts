// A line into the conversation being read leaves the unreads map alone, so a
// subscriber that selects the whole map does not redraw for it. A mark that
// does change still replaces the map.
import "../../support/match_media.ts";
import "../../support/browser_application.ts";
import { assertEquals } from "../../support/assert.ts";

const state = await import("../../../web/ui/state/all.ts");
let store = new state.RoomsStore();
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");

function setup() {
	store = new state.RoomsStore();
	const read = state.ensureRoom(store, dirId("test-dir"), "read-room", { persistId: "read-room" });
	const away = state.ensureRoom(store, dirId("test-dir"), "away-room", { persistId: "away-room" });
	store.set({ activeKey: read.key, visible: true });
	return { read, away };
}

Deno.test("a line into the conversation being read keeps the unreads map", () => {
	const { read } = setup();
	const before = store.get().unreads;
	state.deliver(store, read.key, state.chatItem(store, "alice", "hello", false));
	assertEquals(store.get().unreads === before, true);
	assertEquals(state.historyOf(store, read.key).length, 1);
});

Deno.test("a line into a background conversation changes the map and counts", () => {
	const { away } = setup();
	const before = store.get().unreads;
	state.deliver(store, away.key, state.chatItem(store, "alice", "one", false));
	const once = store.get().unreads;
	assertEquals(once === before, false);
	assertEquals(state.unreadOf(store, away.key).kind, "unread");
	state.deliver(store, away.key, state.chatItem(store, "alice", "two", false));
	const unread = state.unreadOf(store, away.key);
	assertEquals(unread.kind === "unread" && unread.count, 2);
	assertEquals(store.get().unreads === once, false);
});

Deno.test("catching up removes the key", () => {
	const { away } = setup();
	state.deliver(store, away.key, state.chatItem(store, "alice", "one", false));
	assertEquals(store.get().unreads.has(away.key), true);
	store.set({ activeKey: away.key });
	state.markRead(store, away.key);
	assertEquals(state.unreadOf(store, away.key).kind, "rule-only");
	state.clearUnreadRule(store, away.key);
	assertEquals(store.get().unreads.has(away.key), false);
});

Deno.test("a line this page is sending never counts as unread, wherever the reader is when it shows", () => {
	const { away } = setup();
	const before = store.get().unreads;
	state.deliver(store, away.key, state.chatItem(store, "me", "mine", true, "sending"));
	assertEquals(store.get().unreads === before, true);
	assertEquals(state.unreadOf(store, away.key).kind, "caught-up");
});
