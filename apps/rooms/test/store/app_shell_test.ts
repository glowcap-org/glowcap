// What the page around a conversation reads stays as it was while messages arrive.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import type { RoomsSessionController } from "../../web/ui/controller/session.ts";
import { assert } from "../assert.ts";

const store = await import("../../web/ui/store.ts");
const { dirId } = await import("../../web/ui/rooms/directory.ts");
const { Foot } = await import("../../web/ui/sidebar/Foot.tsx");
const { RoomsBrowserProvider } = await import("../../web/ui/controller/browser.ts");
const { RoomsSessionProvider } = await import("../../web/ui/controller/session.ts");
const { RoomsProjectionProvider } = await import("../../web/ui/hooks.ts");

Deno.test("a line does not replace the open conversation", () => {
	const projection = new store.PageProjection();
	const open = store.ensureRoom(projection, dirId("test-dir"), "open-room", { persistId: "open-room" });
	const other = store.ensureRoom(projection, dirId("test-dir"), "other-room", { persistId: "other-room" });
	projection.set({ activeKey: open.key });
	const active = store.activeConvOf(projection.get());
	assert(active != null, "the open conversation was missing");
	store.deliver(projection, other.key, store.chatItem(projection, "ada", "elsewhere", false));
	assert(store.activeConvOf(projection.get()) === active, "a line in another room replaced the open conversation");
	assert(store.unreadTotal(projection.get()) > 0, "the other room's line was not counted unread");
	store.deliver(projection, open.key, store.chatItem(projection, "ada", "here", false));
	assert(store.activeConvOf(projection.get()) === active, "a line in the open room replaced the conversation");
	assert(store.historyOf(projection, open.key).length > 0, "the open room's line was not recorded");
});

Deno.test("the rail foot reads the health of the directory granting its displayed name", () => {
	const view = new store.PageProjection();
	const home = dirId("home");
	const foreign = dirId("foreign");
	store.openDir(view, foreign, "foreign-route");
	store.openDir(view, home, "home-route");
	store.patchDir(view, home, { requestedNick: "ada", nick: "ada", session: "connected" });
	view.set({ managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	store.patchDir(view, foreign, { nick: "bo", session: "reconnecting" });
	const render = () =>
		renderToStaticMarkup(createElement(
			RoomsBrowserProvider,
			{ value: {} as RoomsBrowserController },
			createElement(
				RoomsSessionProvider,
				{ value: {} as RoomsSessionController },
				createElement(
					RoomsProjectionProvider,
					{ value: view },
					createElement(Foot, { dirs: view.get().dirs, home }),
				),
			),
		));
	assert(render().includes('title="here"'), "a foreign outage replaced the home name's standing");
	store.patchDir(view, home, { session: "reconnecting" });
	assert(render().includes('title="here"'), "a drop was said before it lasted");
	store.patchDir(view, home, { overdue: true });
	store.patchDir(view, foreign, { session: "connected" });
	assert(render().includes('title="reconnecting…"'), "another directory hid the home name's outage");
	store.patchDir(view, home, { nick: "" });
	assert(render().includes('title="reconnecting…"'), "the foot let go of a name still being asked for");
	store.patchDir(view, home, { requestedNick: "" });
	assert(render().includes('title="here"'), "the fallback name did not use its own directory's health");
});
