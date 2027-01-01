// Each page projection owns its drafts, conversations, roster, history, and unread state independently.
import "../../support/match_media.ts";
import "../../support/browser_application.ts";
import { assert } from "../../support/assert.ts";
// Two pages in one isolate keep separate presentation. Drafts, conversations,
// rosters, histories, unreads, and who is composing belong to the page that wrote them.

/// <reference lib="dom" />

const state = await import("../../../web/ui/state/all.ts");
const { ActivityRosters } = await import("../../../web/ui/session/rooms/rosters.ts");
const { RoomsTab } = await import("../../../web/ui/session/tab.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");

Deno.test("two pages do not share drafts, conversations, members, typers, histories, or unreads", () => {
	const first = new RoomsTab();
	const second = new RoomsTab();
	const directory = dirId("isolation-dir");
	state.openDir(first.store, directory, "ocapn://isolation.iroh");
	const room = state.ensureRoom(first.store, directory, "general", { persistId: "general" });
	state.switchTo(first.store, room.key);
	state.setDraft(first.store, "only on the first page");
	new ActivityRosters(first.store).apply(room.key, { kind: "roster", names: ["ada"] }, false);
	state.setTyper(first.store, room.key, "ada", true);
	state.deliver(first.store, room.key, state.chatItem(first.store, "ada", "hello", false));
	const waiting = state.ensureRoom(first.store, directory, "side", { persistId: "side" });
	state.deliver(first.store, waiting.key, state.chatItem(first.store, "ada", "waiting", false));

	assert(second.store.get().convs.size === 0, "the second page inherited the first page's conversations");
	assert(second.store.get().drafts.size === 0, "the second page inherited the first page's drafts");
	assert(
		state.membersOf(second.store, room.key).size === 0,
		"the second page inherited the first page's roster",
	);
	assert(
		state.typersOf(second.store, room.key).size === 0,
		"the second page inherited who is composing on the first",
	);
	assert(
		state.historyOf(second.store, room.key).length === 0,
		"the second page inherited the first page's history",
	);
	assert(
		state.unreadOf(second.store, waiting.key).kind === "caught-up",
		"the second page inherited the first page's unread",
	);
	assert(state.draftFor(first.store).text === "only on the first page", "the first page lost its own draft");
	assert(state.membersOf(first.store, room.key).has("ada"), "the first page lost its own roster");
	assert(state.typersOf(first.store, room.key).has("ada"), "the first page lost who is composing");
	assert(state.historyOf(first.store, room.key).length === 1, "the first page lost its own history");
	assert(state.unreadOf(first.store, waiting.key).kind === "unread", "the first page lost its own unread");
});
