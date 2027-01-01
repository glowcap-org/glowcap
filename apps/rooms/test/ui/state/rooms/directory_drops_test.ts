// A drop is described once it has lasted, once for each directory. The test
// runs the wait out, so nothing here waits on a clock.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { assertEquals } from "../../../support/assert.ts";
const { RoomsStore } = await import("../../../../web/ui/state/store.ts");
const { forgetDir, openDir, patchDir } = await import("../../../../web/ui/state/rooms/dirs.ts");
const { ensureRoom } = await import("../../../../web/ui/state/chat/convs.ts");
const { setRoomMembership } = await import("../../../../web/ui/state/rooms/rooms.ts");
const { watchDrops } = await import("../../../../web/ui/state/rooms/directory_drops.ts");
const { saidSession } = await import("../../../../web/ui/state/rooms/directory.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const a = dirId("ocapn://a");
const b = dirId("ocapn://b");

/** A page watching its drops, whose waits `elapse` runs out. */
function watched() {
	const store = new RoomsStore();
	const waits = new Set<() => void>();
	const elapse = () => {
		for (const fire of [...waits]) {
			waits.delete(fire);
			fire();
		}
	};
	const stop = watchDrops(store, {
		after(_ms, fire) {
			waits.add(fire);
			return () => void waits.delete(fire);
		},
	});
	return { store, waits, elapse, stop };
}

Deno.test("a directory's drop is said once it lasts, and a new phase does not start the wait again", () => {
	const { store, waits, elapse, stop } = watched();
	const said = (id = a) => saidSession(store.get().dirs.get(id));
	try {
		openDir(store, a, "ocapn://a");
		openDir(store, b, "ocapn://b");
		patchDir(store, a, { session: "connected" });
		patchDir(store, b, { session: "connected" });
		assertEquals(waits.size, 0, "a first dial that connects ends its wait");

		patchDir(store, a, { session: "reconnecting" });
		patchDir(store, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["connected", 1], "one wait covers the whole drop");
		patchDir(store, a, { session: "connected" });
		assertEquals(waits.size, 0, "a short drop is never said");

		patchDir(store, a, { session: "reconnecting" });
		elapse();
		assertEquals([said(), said(b)], ["reconnecting", "connected"]);
		patchDir(store, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["disconnected", 0], "a drop already said keeps up with its phase");
		patchDir(store, a, { session: "connected" });
		patchDir(store, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["connected", 1], "the next drop waits again");

		forgetDir(store, a);
		assertEquals(waits.size, 0, "a directory the page lets go of leaves no wait");
	} finally {
		stop();
		store.dispose();
	}
});

Deno.test("a directory that connects late has a whole wait to grant the name again", () => {
	const { store, waits, elapse, stop } = watched();
	try {
		openDir(store, a, "ocapn://a");
		patchDir(store, a, { session: "connected", requestedNick: "ada", nick: "ada" });
		patchDir(store, a, { session: "reconnecting", nick: "" });
		const [drop] = waits;
		patchDir(store, a, { session: "connected" });
		assertEquals([waits.size, waits.has(drop)], [1, false], "the drop's own wait ended with it");
		assertEquals(store.get().dirs.get(a)?.saidNick, "ada");
		elapse();
		assertEquals(store.get().dirs.get(a)?.saidNick, "");
	} finally {
		stop();
		store.dispose();
	}
});

Deno.test("a drop keeps the reader's name, and who was in the room until the drop is said", () => {
	const { store, elapse, stop } = watched();
	const name = () => store.get().dirs.get(a)?.saidNick;
	try {
		openDir(store, a, "ocapn://a");
		patchDir(store, a, { session: "connected", requestedNick: "ada", nick: "ada2" });
		const room = ensureRoom(store, a, "general", { persistId: "general" });
		const here = () => store.get().members.has(room.key);
		setRoomMembership(store, room.key, { state: "joined" });
		store.set({ members: new Map([[room.key, new Map([["ada2", { online: true, away: "" }]])]]) });

		patchDir(store, a, { session: "reconnecting", nick: "" });
		setRoomMembership(store, room.key, { state: "joining", watching: false });
		assertEquals([name(), here()], ["ada2", true]);
		elapse();
		assertEquals([name(), here()], ["ada2", false], "a drop that lasts keeps the name alone");
		patchDir(store, a, { requestedNick: "" });
		assertEquals(name(), "", "a name released while out is gone at once");

		patchDir(store, a, { session: "connected", requestedNick: "ada", nick: "ada" });
		patchDir(store, a, { session: "reconnecting", nick: "" });
		patchDir(store, a, { session: "connected" });
		assertEquals(name(), "ada", "a directory that connects has a moment to grant the name again");
		elapse();
		assertEquals(name(), "", "one that does not grant it ends it");
	} finally {
		stop();
		store.dispose();
	}
});
