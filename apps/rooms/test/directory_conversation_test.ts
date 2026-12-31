// A held directory has a conversation of its own: a view, not a room and not a
// workspace row. Pressing the directory selects that view. The card still opens
// from the title. The title's close mark asks to leave, in that card. An empty
// directory's rail row stays while only that view is open, because empty means
// no rooms and no direct lines. The composer is a command line for that
// directory: commands run, their results stay here, and there is no chat.

/// <reference lib="dom" />

import "./support/match_media.ts";
import { assert, assertEquals } from "./assert.ts";

const store = await import("../web/ui/store.ts");
const { dirId } = await import("../web/ui/rooms/directory.ts");
type Page = InstanceType<typeof store.PageProjection>;
const openDirectory = (projection: Page, dir: ReturnType<typeof dirId>, leaving = false) =>
	store.openLayer(projection, { kind: "directory", dir, leaving });
const directoryCard = (projection: Page) => store.layerOf(projection.get().layers, "directory");

Deno.test("a directory conversation does not fill a directory's empty rail row", () => {
	const projection = new store.PageProjection();
	const home = dirId("home-dir");
	const other = dirId("other-dir");
	store.openDir(projection, home, "home-dir");
	store.openDir(projection, other, "other-dir");
	projection.set({ homeDirectory: home });
	store.ensureDirectory(projection, other);
	const empty = store.emptyDirs(projection.get());
	assert(empty.some((dir) => dir.id === other), "a directory with only its view hid its empty row");
	assert(empty.some((dir) => dir.id === home), "the home directory, empty, had no rail row");
	store.ensureRoom(projection, other, "lobby", { persistId: "lobby" });
	assert(
		!store.emptyDirs(projection.get()).some((dir) => dir.id === other),
		"a directory with a room still looked empty",
	);
});

Deno.test("a directory view is selected without opening its card, and putting it away forgets it", () => {
	const projection = new store.PageProjection();
	const directory = dirId("shown-dir");
	store.openDir(projection, directory, "shown-dir");
	const conv = store.ensureDirectory(projection, directory);
	store.switchTo(projection, conv.key);
	assert(projection.get().activeKey === conv.key, "the directory view was not selected");
	assert(directoryCard(projection) === null, "selecting a directory opened its card");
	openDirectory(projection, directory);
	assert(directoryCard(projection)?.dir === directory, "the directory card did not open from about");
	store.dismissDirectoryView(projection, conv.key);
	assert(projection.get().activeKey === null, "closing the directory view did not put the join card up");
	assert(store.getConv(projection, conv.key) === null, "closing the directory view left its row");
});

Deno.test("the title's close mark asks to leave the directory without leaving yet", () => {
	const projection = new store.PageProjection();
	const directory = dirId("shown-dir");
	store.openDir(projection, directory, "shown-dir");
	const conv = store.ensureDirectory(projection, directory);
	store.switchTo(projection, conv.key);
	openDirectory(projection, directory, true);
	assert(directoryCard(projection)?.dir === directory, "asking to leave did not open the directory card");
	assert(directoryCard(projection)?.leaving === true, "the directory card did not open already asking");
	assert(store.getConv(projection, conv.key)?.type === "directory", "asking to leave dropped the directory view");
	assert(projection.get().dirs.has(directory), "asking to leave dropped the directory");
	openDirectory(projection, directory);
	assert(
		directoryCard(projection)?.leaving === false,
		"opening the card about the directory left it asking to leave",
	);
});

Deno.test("forgetting a directory settles the card that was viewing its authority", () => {
	const projection = new store.PageProjection();
	const directory = dirId("departing-dir");
	store.openDir(projection, directory, "departing-dir");
	openDirectory(projection, directory, true);

	store.forgetDir(projection, directory);

	assert(directoryCard(projection) === null, "the removed directory left its card intent standing");
	store.openDir(projection, directory, "departing-dir");
	assert(directoryCard(projection) === null, "reacquiring the directory reopened its old card");
});

Deno.test("the title's close mark asks to leave a room without leaving yet", () => {
	const projection = new store.PageProjection();
	const directory = dirId("home-dir");
	store.openDir(projection, directory, "home-dir");
	const conv = store.ensureRoom(projection, directory, "lobby", { persistId: "lobby" });
	store.switchTo(projection, conv.key);
	store.openConversationCard(projection, "bridge", true);
	const card = () => store.layerOf(projection.get().layers, "conversation");
	assert(card() !== null, "asking to leave did not open the conversation card");
	assert(card()?.leaving === true, "the conversation card did not open already asking");
	assert(card()?.pane === "about", "asking to leave opened a pane other than about");
	assert(store.getConv(projection, conv.key)?.type === "room", "asking to leave dropped the room");
	store.openConversationCard(projection);
	assert(card()?.leaving === false, "opening the card about the room left it asking to leave");
});

Deno.test("leaving a room does not return to a directory view that was only looked at", () => {
	const projection = new store.PageProjection();
	const directory = dirId("home-dir");
	store.openDir(projection, directory, "home-dir");
	projection.set({ homeDirectory: directory });
	const view = store.ensureDirectory(projection, directory);
	const lobby = store.ensureRoom(projection, directory, "lobby", { persistId: "lobby" });
	const aside = store.ensureRoom(projection, directory, "aside", { persistId: "aside" });
	store.switchTo(projection, view.key);
	store.switchTo(projection, aside.key);
	store.forgetConv(projection, aside.key);
	const next = store.nextStandingKey(projection.get().convs);
	assert(next === lobby.key, "leaving a room returned to a directory view instead of the room behind it");
	assert(store.getConv(projection, view.key)?.type === "directory", "leaving a room dropped the directory view");
});

Deno.test("remembering a submission after its conversation left preserves the next draft", () => {
	const projection = new store.PageProjection();
	const directory = dirId("shown-dir");
	store.openDir(projection, directory, "shown-dir");
	const keep = store.ensureRoom(projection, directory, "keep", { persistId: "keep" });
	const leave = store.ensureRoom(projection, directory, "leave", { persistId: "leave" });
	store.switchTo(projection, keep.key);
	store.setDraft(projection, "keep me");
	store.switchTo(projection, leave.key);
	store.forgetConv(projection, leave.key);
	store.switchTo(projection, keep.key);
	store.rememberLastSent(projection, leave.key, "/leave");
	assert(
		store.draftFor(projection, keep.key).text === "keep me",
		"clearing a conversation that had left emptied the next one's draft",
	);
	assert(
		store.lastSentFor(projection, leave.key) === undefined,
		"last sent was revived on a conversation that had left",
	);
});

Deno.test("a room waiting on a directory that is not connected is not joining", () => {
	const projection = new store.PageProjection();
	const away = dirId("away-dir");
	store.openDir(projection, away, "away-dir");
	const room = store.ensureRoom(projection, away, "garden", { persistId: "garden" });
	assert(room.membership.state === "joining", "a new room was not joining");
	assertEquals(store.roomPlace(projection.get(), room), "joining");
	store.patchDir(projection, away, { session: "disconnected" });
	assertEquals(store.roomPlace(projection.get(), room), "joining", "it may come back at once");
	store.patchDir(projection, away, { overdue: true });
	assertEquals(store.roomPlace(projection.get(), room), "away");
});

Deno.test("leaving a room for the front page closes the card about it", () => {
	const projection = new store.PageProjection();
	const directory = dirId("shown-dir");
	store.openDir(projection, directory, "shown-dir");
	store.switchTo(projection, store.ensureRoom(projection, directory, "lobby", { persistId: "lobby" }).key);
	store.openConversationCard(projection, "about", true);
	store.clearConv(projection);
	const { activeKey, layers } = projection.get();
	assert(activeKey === null && layers.open.length === 0, "the card outlived the room it was about");
});

Deno.test("with no conversation open, a room is named in the home directory whichever directory came first", () => {
	const projection = new store.PageProjection();
	const [elsewhere, home] = [dirId("elsewhere"), dirId("home")];
	store.openDir(projection, elsewhere, "127.0.0.1:1");
	store.openDir(projection, home, "127.0.0.1:2");
	assert(store.actingDir(projection.get())?.id === elsewhere, "a tab with no home takes the first it holds");
	projection.set({ homeDirectory: home });
	assert(store.actingDir(projection.get())?.id === home, "a room would have been named elsewhere");
	const room = store.ensureRoom(projection, elsewhere, "annex", { persistId: "annex" });
	store.showConv(projection, room.key);
	assert(store.actingDir(projection.get())?.id === elsewhere, "the open room's directory comes first");
});
