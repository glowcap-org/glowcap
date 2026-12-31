// When a line can go in a direct conversation, and when it would reach nobody
// or somebody else.
import "../support/match_media.ts";
import { assertEquals } from "../assert.ts";
import { registrationId } from "../support/registration.ts";
import type { DmConv } from "../../web/ui/rooms/conversation.ts";
import { dirId } from "../../web/ui/rooms/directory.ts";
import { openDir, setDmable } from "../../web/ui/store/dirs.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { headedToWrite, mayWrite, writingPhase } from "../../web/ui/store/writing.ts";
import { ensureRoom, patchDir, setRoomMembership } from "../../web/ui/store.ts";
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
	const projection = new PageProjection();
	try {
		openDir(projection, home, "127.0.0.1:1");
		setDmable(projection, home, "Bo", holder, true);
		projection.set({
			managedAccess: {
				status: "active",
				effective: { permissions: permitted ? ["interactWorkspace"] : ["observeWorkspace"] },
			},
		});
		const target = { kind: "direct", directory: home, peer: "Bo" } as const;
		if (opening) projection.set({ opening: new Map([[null, { target }]]) });
		return mayWrite(projection.get(), conv);
	} finally {
		projection.dispose();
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
	const projection = new PageProjection();
	try {
		openDir(projection, home, "127.0.0.1:1");
		patchDir(projection, home, { session: "connected", requestedNick: "sam" });
		projection.set({ managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
		const { key } = ensureRoom(projection, home, "garden", { persistId: "garden" });
		const stands = () => {
			const room = projection.get().convs.get(key)!;
			return [writingPhase(projection.get(), room), headedToWrite(projection.get(), room)];
		};
		assertEquals(stands(), ["between", true]);
		setRoomMembership(projection, key, { state: "joining", watching: true });
		assertEquals(stands(), ["between", false], "they asked only to watch");
		setRoomMembership(projection, key, { state: "joining" });
		patchDir(projection, home, { requestedNick: "" });
		assertEquals(stands(), ["between", false], "they gave their name back");
		patchDir(projection, home, { session: "disconnected" });
		assertEquals(stands()[0], "between", "its directory may come back at once");
		patchDir(projection, home, { overdue: true });
		assertEquals(stands()[0], "closed", "its directory is not connected");
	} finally {
		projection.dispose();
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
