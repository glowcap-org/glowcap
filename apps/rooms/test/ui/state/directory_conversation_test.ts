// A held directory has a conversation of its own: a view, not a room and not a
// workspace row. Pressing the directory selects that view. The card still opens
// from the title. The title's close mark asks to leave, in that card. An empty
// directory's rail row stays while only that view is open, because empty means
// no rooms and no direct lines. The composer is a command line for that
// directory: commands run, their results stay here, and there is no chat.

/// <reference lib="dom" />

import "../../support/match_media.ts";
import { assert, assertEquals } from "../../support/assert.ts";

const state = await import("../../../web/ui/state/all.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
type Page = InstanceType<typeof state.RoomsStore>;
const openDirectory = (store: Page, dir: ReturnType<typeof dirId>, leaving = false) =>
	state.openLayer(store, { kind: "directory", dir, leaving });
const directoryCard = (store: Page) => state.layerOf(store.get().layers, "directory");

Deno.test("a directory conversation does not fill a directory's empty rail row", () => {
	const store = new state.RoomsStore();
	const home = dirId("home-dir");
	const other = dirId("other-dir");
	state.openDir(store, home, "home-dir");
	state.openDir(store, other, "other-dir");
	store.set({ homeDirectory: home });
	state.ensureDirectory(store, other);
	const empty = state.emptyDirs(store.get());
	assert(empty.some((dir) => dir.id === other), "a directory with only its view hid its empty row");
	assert(empty.some((dir) => dir.id === home), "the home directory, empty, had no rail row");
	state.ensureRoom(store, other, "lobby", { persistId: "lobby" });
	assert(
		!state.emptyDirs(store.get()).some((dir) => dir.id === other),
		"a directory with a room still looked empty",
	);
});

Deno.test("a directory view is selected without opening its card, and putting it away forgets it", () => {
	const store = new state.RoomsStore();
	const directory = dirId("shown-dir");
	state.openDir(store, directory, "shown-dir");
	const conv = state.ensureDirectory(store, directory);
	state.switchTo(store, conv.key);
	assert(store.get().activeKey === conv.key, "the directory view was not selected");
	assert(directoryCard(store) === null, "selecting a directory opened its card");
	openDirectory(store, directory);
	assert(directoryCard(store)?.dir === directory, "the directory card did not open from about");
	state.dismissDirectoryView(store, conv.key);
	assert(store.get().activeKey === null, "closing the directory view did not put the join card up");
	assert(state.getConv(store, conv.key) === null, "closing the directory view left its row");
});

Deno.test("the title's close mark asks to leave the directory without leaving yet", () => {
	const store = new state.RoomsStore();
	const directory = dirId("shown-dir");
	state.openDir(store, directory, "shown-dir");
	const conv = state.ensureDirectory(store, directory);
	state.switchTo(store, conv.key);
	openDirectory(store, directory, true);
	assert(directoryCard(store)?.dir === directory, "asking to leave did not open the directory card");
	assert(directoryCard(store)?.leaving === true, "the directory card did not open already asking");
	assert(state.getConv(store, conv.key)?.type === "directory", "asking to leave dropped the directory view");
	assert(store.get().dirs.has(directory), "asking to leave dropped the directory");
	openDirectory(store, directory);
	assert(
		directoryCard(store)?.leaving === false,
		"opening the card about the directory left it asking to leave",
	);
});

Deno.test("forgetting a directory settles the card that was viewing its authority", () => {
	const store = new state.RoomsStore();
	const directory = dirId("departing-dir");
	state.openDir(store, directory, "departing-dir");
	openDirectory(store, directory, true);

	state.forgetDir(store, directory);

	assert(directoryCard(store) === null, "the removed directory left its card intent standing");
	state.openDir(store, directory, "departing-dir");
	assert(directoryCard(store) === null, "reacquiring the directory reopened its old card");
});

Deno.test("the title's close mark asks to leave a room without leaving yet", () => {
	const store = new state.RoomsStore();
	const directory = dirId("home-dir");
	state.openDir(store, directory, "home-dir");
	const conv = state.ensureRoom(store, directory, "lobby", { persistId: "lobby" });
	state.switchTo(store, conv.key);
	state.openConversationCard(store, "bridge", true);
	const card = () => state.layerOf(store.get().layers, "conversation");
	assert(card() !== null, "asking to leave did not open the conversation card");
	assert(card()?.leaving === true, "the conversation card did not open already asking");
	assert(card()?.pane === "about", "asking to leave opened a pane other than about");
	assert(state.getConv(store, conv.key)?.type === "room", "asking to leave dropped the room");
	state.openConversationCard(store);
	assert(card()?.leaving === false, "opening the card about the room left it asking to leave");
});

Deno.test("leaving a room does not return to a directory view that was only looked at", () => {
	const store = new state.RoomsStore();
	const directory = dirId("home-dir");
	state.openDir(store, directory, "home-dir");
	store.set({ homeDirectory: directory });
	const view = state.ensureDirectory(store, directory);
	const lobby = state.ensureRoom(store, directory, "lobby", { persistId: "lobby" });
	const aside = state.ensureRoom(store, directory, "aside", { persistId: "aside" });
	state.switchTo(store, view.key);
	state.switchTo(store, aside.key);
	state.forgetConv(store, aside.key);
	const next = state.nextStandingKey(store.get().convs);
	assert(next === lobby.key, "leaving a room returned to a directory view instead of the room behind it");
	assert(state.getConv(store, view.key)?.type === "directory", "leaving a room dropped the directory view");
});

Deno.test("remembering a submission after its conversation left preserves the next draft", () => {
	const store = new state.RoomsStore();
	const directory = dirId("shown-dir");
	state.openDir(store, directory, "shown-dir");
	const keep = state.ensureRoom(store, directory, "keep", { persistId: "keep" });
	const leave = state.ensureRoom(store, directory, "leave", { persistId: "leave" });
	state.switchTo(store, keep.key);
	state.setDraft(store, "keep me");
	state.switchTo(store, leave.key);
	state.forgetConv(store, leave.key);
	state.switchTo(store, keep.key);
	state.rememberLastSent(store, leave.key, "/leave");
	assert(
		state.draftFor(store, keep.key).text === "keep me",
		"clearing a conversation that had left emptied the next one's draft",
	);
	assert(
		state.lastSentFor(store, leave.key) === undefined,
		"last sent was revived on a conversation that had left",
	);
});

Deno.test("a room waiting on a directory that is not connected is not joining", () => {
	const store = new state.RoomsStore();
	const away = dirId("away-dir");
	state.openDir(store, away, "away-dir");
	const room = state.ensureRoom(store, away, "garden", { persistId: "garden" });
	assert(room.membership.state === "joining", "a new room was not joining");
	assertEquals(state.roomPlace(store.get(), room), "joining");
	state.patchDir(store, away, { session: "disconnected" });
	assertEquals(state.roomPlace(store.get(), room), "joining", "it may come back at once");
	state.patchDir(store, away, { overdue: true });
	assertEquals(state.roomPlace(store.get(), room), "away");
});

Deno.test("leaving a room for the front page closes the card about it", () => {
	const store = new state.RoomsStore();
	const directory = dirId("shown-dir");
	state.openDir(store, directory, "shown-dir");
	state.switchTo(store, state.ensureRoom(store, directory, "lobby", { persistId: "lobby" }).key);
	state.openConversationCard(store, "about", true);
	state.clearConv(store);
	const { activeKey, layers } = store.get();
	assert(activeKey === null && layers.open.length === 0, "the card outlived the room it was about");
});

Deno.test("with no conversation open, a room is named in the home directory whichever directory came first", () => {
	const store = new state.RoomsStore();
	const [elsewhere, home] = [dirId("elsewhere"), dirId("home")];
	state.openDir(store, elsewhere, "127.0.0.1:1");
	state.openDir(store, home, "127.0.0.1:2");
	assert(state.actingDir(store.get())?.id === elsewhere, "a tab with no home takes the first it holds");
	store.set({ homeDirectory: home });
	assert(state.actingDir(store.get())?.id === home, "a room would have been named elsewhere");
	const room = state.ensureRoom(store, elsewhere, "annex", { persistId: "annex" });
	state.showConv(store, room.key);
	assert(state.actingDir(store.get())?.id === elsewhere, "the open room's directory comes first");
});
