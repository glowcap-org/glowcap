// What the page around a conversation reads stays as it was while messages arrive.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import type { AppActs } from "../../../web/ui/state/app_acts.ts";
import type { SessionActs } from "../../../web/ui/session/acts.ts";
import { assert } from "../../support/assert.ts";

const state = await import("../../../web/ui/state/all.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const { Foot } = await import("../../../web/ui/sidebar/Foot.tsx");
const { AppActsProvider } = await import("../../../web/ui/state/app_acts.ts");
const { SessionActsProvider } = await import("../../../web/ui/session/acts.ts");
const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");

Deno.test("a line does not replace the open conversation", () => {
	const store = new state.RoomsStore();
	const open = state.ensureRoom(store, dirId("test-dir"), "open-room", { persistId: "open-room" });
	const other = state.ensureRoom(store, dirId("test-dir"), "other-room", { persistId: "other-room" });
	store.set({ activeKey: open.key });
	const active = state.activeConvOf(store.get());
	assert(active != null, "the open conversation was missing");
	state.deliver(store, other.key, state.chatItem(store, "ada", "elsewhere", false));
	assert(state.activeConvOf(store.get()) === active, "a line in another room replaced the open conversation");
	assert(state.unreadTotal(store.get()) > 0, "the other room's line was not counted unread");
	state.deliver(store, open.key, state.chatItem(store, "ada", "here", false));
	assert(state.activeConvOf(store.get()) === active, "a line in the open room replaced the conversation");
	assert(state.historyOf(store, open.key).length > 0, "the open room's line was not recorded");
});

Deno.test("the rail foot reads the health of the directory granting its displayed name", () => {
	const view = new state.RoomsStore();
	const home = dirId("home");
	const foreign = dirId("foreign");
	state.openDir(view, foreign, "foreign-route");
	state.openDir(view, home, "home-route");
	state.patchDir(view, home, { requestedNick: "ada", nick: "ada", session: "connected" });
	view.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	state.patchDir(view, foreign, { nick: "bo", session: "reconnecting" });
	const render = () =>
		renderToStaticMarkup(createElement(
			AppActsProvider,
			{ value: {} as AppActs },
			createElement(
				SessionActsProvider,
				{ value: {} as SessionActs },
				createElement(
					RoomsStoreProvider,
					{ value: view },
					createElement(Foot, { dirs: view.get().dirs, home }),
				),
			),
		));
	assert(render().includes('title="here"'), "a foreign outage replaced the home name's standing");
	state.patchDir(view, home, { session: "reconnecting" });
	assert(render().includes('title="here"'), "a drop was said before it lasted");
	state.patchDir(view, home, { overdue: true });
	state.patchDir(view, foreign, { session: "connected" });
	assert(render().includes('title="reconnecting…"'), "another directory hid the home name's outage");
	state.patchDir(view, home, { nick: "" });
	assert(render().includes('title="reconnecting…"'), "the foot let go of a name still being asked for");
	state.patchDir(view, home, { requestedNick: "" });
	assert(render().includes('title="here"'), "the fallback name did not use its own directory's health");
});
