// A drop is described once it has lasted, once for each directory. The test
// runs the wait out, so nothing here waits on a clock.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { assertEquals } from "./assert.ts";
const { PageProjection } = await import("../web/ui/store/projection.ts");
const { forgetDir, openDir, patchDir } = await import("../web/ui/store/dirs.ts");
const { ensureRoom } = await import("../web/ui/store/convs.ts");
const { setRoomMembership } = await import("../web/ui/store/rooms.ts");
const { watchDrops } = await import("../web/ui/rooms/directory_drops.ts");
const { dirId, saidSession } = await import("../web/ui/rooms/directory.ts");
const a = dirId("ocapn://a");
const b = dirId("ocapn://b");

/** A page watching its drops, whose waits `elapse` runs out. */
function watched() {
	const projection = new PageProjection();
	const waits = new Set<() => void>();
	const elapse = () => {
		for (const fire of [...waits]) {
			waits.delete(fire);
			fire();
		}
	};
	const stop = watchDrops(projection, (fire) => {
		waits.add(fire);
		return () => void waits.delete(fire);
	});
	return { projection, waits, elapse, stop };
}

Deno.test("a directory's drop is said once it lasts, and a new phase does not start the wait again", () => {
	const { projection, waits, elapse, stop } = watched();
	const said = (id = a) => saidSession(projection.get().dirs.get(id));
	try {
		openDir(projection, a, "ocapn://a");
		openDir(projection, b, "ocapn://b");
		patchDir(projection, a, { session: "connected" });
		patchDir(projection, b, { session: "connected" });
		assertEquals(waits.size, 0, "a first dial that connects ends its wait");

		patchDir(projection, a, { session: "reconnecting" });
		patchDir(projection, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["connected", 1], "one wait covers the whole drop");
		patchDir(projection, a, { session: "connected" });
		assertEquals(waits.size, 0, "a short drop is never said");

		patchDir(projection, a, { session: "reconnecting" });
		elapse();
		assertEquals([said(), said(b)], ["reconnecting", "connected"]);
		patchDir(projection, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["disconnected", 0], "a drop already said keeps up with its phase");
		patchDir(projection, a, { session: "connected" });
		patchDir(projection, a, { session: "disconnected" });
		assertEquals([said(), waits.size], ["connected", 1], "the next drop waits again");

		forgetDir(projection, a);
		assertEquals(waits.size, 0, "a directory the page lets go of leaves no wait");
	} finally {
		stop();
		projection.dispose();
	}
});

Deno.test("a directory that connects late has a whole wait to grant the name again", () => {
	const { projection, waits, elapse, stop } = watched();
	try {
		openDir(projection, a, "ocapn://a");
		patchDir(projection, a, { session: "connected", requestedNick: "ada", nick: "ada" });
		patchDir(projection, a, { session: "reconnecting", nick: "" });
		const [drop] = waits;
		patchDir(projection, a, { session: "connected" });
		assertEquals([waits.size, waits.has(drop)], [1, false], "the drop's own wait ended with it");
		assertEquals(projection.get().dirs.get(a)?.saidNick, "ada");
		elapse();
		assertEquals(projection.get().dirs.get(a)?.saidNick, "");
	} finally {
		stop();
		projection.dispose();
	}
});

Deno.test("a drop keeps the reader's name, and who was in the room until the drop is said", () => {
	const { projection, elapse, stop } = watched();
	const name = () => projection.get().dirs.get(a)?.saidNick;
	try {
		openDir(projection, a, "ocapn://a");
		patchDir(projection, a, { session: "connected", requestedNick: "ada", nick: "ada2" });
		const room = ensureRoom(projection, a, "general", { persistId: "general" });
		const here = () => projection.get().members.has(room.key);
		setRoomMembership(projection, room.key, { state: "joined" });
		projection.set({ members: new Map([[room.key, new Map([["ada2", { online: true, away: "" }]])]]) });

		patchDir(projection, a, { session: "reconnecting", nick: "" });
		setRoomMembership(projection, room.key, { state: "joining", watching: false });
		assertEquals([name(), here()], ["ada2", true]);
		elapse();
		assertEquals([name(), here()], ["ada2", false], "a drop that lasts keeps the name alone");
		patchDir(projection, a, { requestedNick: "" });
		assertEquals(name(), "", "a name released while out is gone at once");

		patchDir(projection, a, { session: "connected", requestedNick: "ada", nick: "ada" });
		patchDir(projection, a, { session: "reconnecting", nick: "" });
		patchDir(projection, a, { session: "connected" });
		assertEquals(name(), "ada", "a directory that connects has a moment to grant the name again");
		elapse();
		assertEquals(name(), "", "one that does not grant it ends it");
	} finally {
		stop();
		projection.dispose();
	}
});
