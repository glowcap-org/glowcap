// What the roster says while it lists nobody: that the list is on its way, or why none is coming.
/// <reference lib="dom" />
import { dirId } from "../../../web/ui/rust/directory_id.ts";
import "../../support/match_media.ts";
import "../../support/browser_application.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assertEquals } from "../../support/assert.ts";
import { NO_SUCH_ROOM, NOT_ROOM_MEMBER } from "../../../lib/generated/failure_codes.ts";
import { rosterNotIn, rosterWaiting } from "../../../lib/text/conversation.ts";
import type { RoomMembership } from "../../../web/ui/state/chat/conversation.ts";

const { RoomsStore } = await import("../../../web/ui/state/store.ts");
const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");
const { Members } = await import("../../../web/ui/chat/Members.tsx");
const { openDir, patchDir } = await import("../../../web/ui/state/rooms/dirs.ts");
const { ensureRoom, getConv } = await import("../../../web/ui/state/chat/convs.ts");
const { setRoomMembership } = await import("../../../web/ui/state/rooms/rooms.ts");

const home = dirId("127.0.0.1:1");

/** Whether the roster holds loading lines or says the reader is out, after alice was listed and the room then moved to `next`. */
function said(next: RoomMembership): { waiting: boolean; out: boolean } {
	const store = new RoomsStore();
	openDir(store, home, "127.0.0.1:1");
	patchDir(store, home, { session: "connected", overdue: false });
	const { key } = ensureRoom(store, home, "general", { persistId: "general" });
	setRoomMembership(store, key, { state: "joined" });
	store.set({ members: new Map([[key, new Map([["alice", { online: true, away: "" }]])]]) });
	setRoomMembership(store, key, next);
	if (next.state !== "unavailable") store.set({ members: new Map() });
	const conv = getConv(store, key);
	if (conv?.type !== "room") throw new Error("the room is gone from the store");
	store.api.getInitialState = store.api.getState;
	const markup = renderToStaticMarkup(
		h(RoomsStoreProvider, { value: store }, h(Members, { conv, shown: true })),
	);
	store.dispose();
	return {
		waiting: markup.includes("loading-rows") && markup.includes(rosterWaiting) && !markup.includes("data-quiet"),
		out: markup.includes(rosterNotIn),
	};
}

Deno.test("a room on its way in waits for its roster", () => {
	assertEquals(said({ state: "joining" }), { waiting: true, out: false });
});

Deno.test("a reader who is out of the room waits for nothing, however they came to be out", () => {
	for (const stopped of [undefined, NOT_ROOM_MEMBER, NO_SUCH_ROOM]) {
		assertEquals(said({ state: "unavailable", issue: "", stopped }), { waiting: false, out: true });
	}
});
