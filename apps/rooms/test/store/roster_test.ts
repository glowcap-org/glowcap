// Session activity updates the roster independently of room facts.
/// <reference lib="dom" />
import "../support/match_media.ts";
import "../support/browser_application.ts";
import { assert, assertEquals } from "../assert.ts";

const store = await import("../../web/ui/store.ts");
const { dirId } = await import("../../web/ui/rooms/directory.ts");
const { ActivityRosters } = await import("../../web/ui/session/managed/rooms/rosters.ts");
const projection = new store.PageProjection();

Deno.test("live presence changes only the roster", () => {
	const room = store.ensureRoom(projection, dirId("test-dir"), "roster-identity", { persistId: "roster-identity" });
	const rosters = new ActivityRosters(projection);
	const join = { kind: "join", name: "bob" } as const;
	rosters.apply(room.key, join, false);
	const roster = store.membersOf(projection, room.key);
	assertEquals([...roster.keys()], ["bob"]);
	rosters.apply(room.key, join, false);
	assert(store.membersOf(projection, room.key) === roster, "a repeated join replaced the roster");
	rosters.apply(room.key, { kind: "away", name: "bob", reason: "lunch" }, false);
	assert(store.getConv(projection, room.key) === room, "an away message replaced the conversation");
	assertEquals(store.membersOf(projection, room.key).get("bob")?.away, "lunch");
	rosters.apply(room.key, join, false);
	assertEquals(store.membersOf(projection, room.key).get("bob"), { online: true, away: "" });
});

Deno.test("catching up publishes the roster once and preserves room facts", () => {
	const room = store.ensureRoom(projection, dirId("test-dir"), "roster-replay", { persistId: "roster-replay" });
	const rosters = new ActivityRosters(projection);
	store.setSubject(projection, room.key, { description: "Shared work" });
	store.setLineBytes(projection, room.key, 4096);
	const before = store.getConv(projection, room.key);
	rosters.apply(room.key, { kind: "roster", names: ["ada"] }, true);
	rosters.apply(room.key, { kind: "join", name: "bo" }, true);
	assertEquals(store.membersOf(projection, room.key).size, 0);
	rosters.caughtUp();
	const roster = store.membersOf(projection, room.key);
	assertEquals([...roster.keys()], ["ada", "bo"]);
	rosters.caughtUp();
	assert(store.membersOf(projection, room.key) === roster, "an empty catch-up replaced the roster");
	assert(store.getConv(projection, room.key) === before, "the replay replaced the conversation");
});

Deno.test("a repeated bridge announcement leaves the conversation in place", () => {
	const dir = dirId("test-dir");
	const room = store.ensureRoom(projection, dir, "roster-bridge", { persistId: "roster-bridge" });
	const bridge = { prefix: "irc/", badge: "IRC", said: "Bridged from libera.", scope: "Libera" };
	store.setBridgeFacts(projection, room.key, bridge);
	const bridged = store.getConv(projection, room.key);
	assertEquals(bridged?.type === "room" ? bridged.bridge?.badge : null, "IRC");
	store.setBridgeFacts(projection, room.key, { ...bridge });
	assert(store.getConv(projection, room.key) === bridged, "an equal bridge replaced the conversation");
	store.forgetConv(projection, room.key);
	assertEquals(store.ensureRoom(projection, dir, room.id, { persistId: room.id }).bridge, undefined);
});

Deno.test("late activity cannot restore a forgotten conversation's roster", () => {
	const room = store.ensureRoom(projection, dirId("test-dir"), "roster-forget", { persistId: "roster-forget" });
	const rosters = new ActivityRosters(projection);
	rosters.apply(room.key, { kind: "join", name: "bob" }, false);
	rosters.apply(room.key, { kind: "join", name: "ada" }, true);
	store.forgetConv(projection, room.key);
	const after = projection.get().members;
	assertEquals(store.membersOf(projection, room.key).size, 0);
	rosters.caughtUp();
	assert(projection.get().members === after, "late activity republished the roster");
});

Deno.test("a subject replaces its link exactly, and taking it down clears both", () => {
	const projection = new store.PageProjection();
	const room = store.ensureRoom(projection, dirId("test-dir"), "subject-link", { persistId: "subject-link" });
	const subjectOf = () => {
		const conv = store.getConv(projection, room.key);
		return conv?.type === "room" ? conv.subject : null;
	};
	const board = "ocapn://host.tcp/s/Ym9hcmQ";
	store.setSubject(projection, room.key, { description: "the board", link: board });
	assertEquals(subjectOf(), { description: "the board", link: board });
	store.setSubject(projection, room.key, { description: "the board" });
	assertEquals(subjectOf(), { description: "the board" });
	store.setSubject(projection, room.key, { description: "the board", link: board });
	store.setSubject(projection, room.key, { description: "" });
	assertEquals(subjectOf(), undefined);
});
