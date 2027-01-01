// When a line can go in a direct conversation, and when it would reach nobody
// or somebody else.
import { dirId } from "../../web/ui/rust/directory_id.ts";
import "../support/match_media.ts";
import { assertEquals } from "../assert.ts";
import { registrationId } from "../support/registration.ts";
import type { DmConv } from "../../web/ui/state/chat/conversation.ts";
import { openDir, setDmable } from "../../web/ui/state/rooms/dirs.ts";
import { RoomsStore } from "../../web/ui/state/store.ts";
import { headedToWrite, mayWrite, writingPhase } from "../../web/ui/state/chat/writing.ts";
import { ensureRoom, patchDir, setRoomMembership } from "../../web/ui/state/all.ts";
import { writingLook } from "../../web/ui/panes/writing.tsx";

const home = dirId("127.0.0.1:1");
const peer = registrationId(7);
const live: DmConv = {
	type: "dm",
	id: "Bo",
	persistId: "dm-bo",
	key: "dm:bo",
	dir: home,
	peerRegistrationId: peer,
	line: { state: "live" },
};

/** Whether a line can go to `conv`, with bo's name held by `holder`. */
function writes(conv: DmConv, holder = peer, opening = false, permitted = true): boolean {
	const store = new RoomsStore();
	try {
		openDir(store, home, "127.0.0.1:1");
		setDmable(store, home, "Bo", holder, true);
		store.set({
			access: {
				status: "active",
				effective: { permissions: permitted ? ["interactWorkspace"] : ["observeWorkspace"] },
			},
		});
		const target = { kind: "direct", directory: home, peer: "Bo" } as const;
		if (opening) store.set({ opening: new Map([[null, { target }]]) });
		return mayWrite(store.get(), conv);
	} finally {
		store.dispose();
	}
}

Deno.test("a direct line takes a message only while it is live and still reaches the same person", () => {
	assertEquals(writes(live), true);
	assertEquals(writes({ ...live, line: { state: "closed" } }), false, "it ended");
	assertEquals(writes(live, peer, true), false, "it is being opened again");
	assertEquals(writes(live, registrationId(8)), false, "somebody else has the name now");
	assertEquals(writes(live, peer, false, false), false, "this link may only read");
});

Deno.test("a room on its way is neither open nor closed, and is headed where its reader asked to be", () => {
	const store = new RoomsStore();
	try {
		openDir(store, home, "127.0.0.1:1");
		patchDir(store, home, { session: "connected", requestedNick: "sam" });
		store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
		const { key } = ensureRoom(store, home, "garden", { persistId: "garden" });
		const stands = () => {
			const room = store.get().convs.get(key)!;
			return [writingPhase(store.get(), room), headedToWrite(store.get(), room)];
		};
		assertEquals(stands(), ["between", true]);
		setRoomMembership(store, key, { state: "joining", watching: true });
		assertEquals(stands(), ["between", false], "they asked only to watch");
		setRoomMembership(store, key, { state: "joining" });
		patchDir(store, home, { requestedNick: "" });
		assertEquals(stands(), ["between", false], "they gave their name back");
		patchDir(store, home, { session: "disconnected" });
		assertEquals(stands()[0], "between", "its directory may come back at once");
		patchDir(store, home, { overdue: true });
		assertEquals(stands()[0], "closed", "its directory is not connected");
	} finally {
		store.dispose();
	}
});

Deno.test("the composer keeps its last look until the conversation settles", () => {
	const look = (tall: boolean, why: string, key = "a") => ({ key, tall, place: null, why });
	for (const tall of [true, false]) {
		const last = look(tall, "last");
		for (const headed of [true, false]) {
			const now = look(headed, "now");
			assertEquals(writingLook(last, now, true, false), last, "nothing moves on the way");
			assertEquals(writingLook(last, now, true, true), look(tall, "now"), "a long wait speaks where it stands");
			assertEquals(writingLook(last, now, false, false), now, "it moves once it has settled");
			assertEquals(
				writingLook(look(tall, "", "b"), now, true, false),
				now,
				"another conversation's look is not kept",
			);
		}
	}
});
