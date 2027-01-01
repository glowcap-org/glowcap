// Session activity updates the roster independently of room facts.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import "../../../support/browser_application.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

const state = await import("../../../../web/ui/state/all.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { ActivityRosters } = await import("../../../../web/ui/session/rooms/rosters.ts");
const store = new state.RoomsStore();

Deno.test("live presence changes only the roster", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "roster-identity", { persistId: "roster-identity" });
	const rosters = new ActivityRosters(store);
	const join = { kind: "join", name: "bob" } as const;
	rosters.apply(room.key, join, false);
	const roster = state.membersOf(store, room.key);
	assertEquals([...roster.keys()], ["bob"]);
	rosters.apply(room.key, join, false);
	assert(state.membersOf(store, room.key) === roster, "a repeated join replaced the roster");
	rosters.apply(room.key, { kind: "away", name: "bob", reason: "lunch" }, false);
	assert(state.getConv(store, room.key) === room, "an away message replaced the conversation");
	assertEquals(state.membersOf(store, room.key).get("bob")?.away, "lunch");
	rosters.apply(room.key, join, false);
	assertEquals(state.membersOf(store, room.key).get("bob"), { online: true, away: "" });
});

Deno.test("catching up publishes the roster once and preserves room facts", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "roster-replay", { persistId: "roster-replay" });
	const rosters = new ActivityRosters(store);
	state.setSubject(store, room.key, { description: "Shared work" });
	state.setLineBytes(store, room.key, 4096);
	const before = state.getConv(store, room.key);
	rosters.apply(room.key, { kind: "roster", names: ["ada"] }, true);
	rosters.apply(room.key, { kind: "join", name: "bo" }, true);
	assertEquals(state.membersOf(store, room.key).size, 0);
	rosters.caughtUp();
	const roster = state.membersOf(store, room.key);
	assertEquals([...roster.keys()], ["ada", "bo"]);
	rosters.caughtUp();
	assert(state.membersOf(store, room.key) === roster, "an empty catch-up replaced the roster");
	assert(state.getConv(store, room.key) === before, "the replay replaced the conversation");
});

Deno.test("a repeated bridge announcement leaves the conversation in place", () => {
	const dir = dirId("test-dir");
	const room = state.ensureRoom(store, dir, "roster-bridge", { persistId: "roster-bridge" });
	const bridge = { prefix: "irc/", badge: "IRC", said: "Bridged from libera.", scope: "Libera" };
	state.setBridgeFacts(store, room.key, bridge);
	const bridged = state.getConv(store, room.key);
	assertEquals(bridged?.type === "room" ? bridged.bridge?.badge : null, "IRC");
	state.setBridgeFacts(store, room.key, { ...bridge });
	assert(state.getConv(store, room.key) === bridged, "an equal bridge replaced the conversation");
	state.forgetConv(store, room.key);
	assertEquals(state.ensureRoom(store, dir, room.id, { persistId: room.id }).bridge, undefined);
});

Deno.test("late activity cannot restore a forgotten conversation's roster", () => {
	const room = state.ensureRoom(store, dirId("test-dir"), "roster-forget", { persistId: "roster-forget" });
	const rosters = new ActivityRosters(store);
	rosters.apply(room.key, { kind: "join", name: "bob" }, false);
	rosters.apply(room.key, { kind: "join", name: "ada" }, true);
	state.forgetConv(store, room.key);
	const after = store.get().members;
	assertEquals(state.membersOf(store, room.key).size, 0);
	rosters.caughtUp();
	assert(store.get().members === after, "late activity republished the roster");
});

Deno.test("a subject replaces its link exactly, and taking it down clears both", () => {
	const store = new state.RoomsStore();
	const room = state.ensureRoom(store, dirId("test-dir"), "subject-link", { persistId: "subject-link" });
	const subjectOf = () => {
		const conv = state.getConv(store, room.key);
		return conv?.type === "room" ? conv.subject : null;
	};
	const board = "ocapn://host.tcp/s/Ym9hcmQ";
	state.setSubject(store, room.key, { description: "the board", link: board });
	assertEquals(subjectOf(), { description: "the board", link: board });
	state.setSubject(store, room.key, { description: "the board" });
	assertEquals(subjectOf(), { description: "the board" });
	state.setSubject(store, room.key, { description: "the board", link: board });
	state.setSubject(store, room.key, { description: "" });
	assertEquals(subjectOf(), undefined);
});
