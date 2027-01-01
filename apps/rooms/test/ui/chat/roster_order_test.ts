// The member list and its arrival animations agree on each row’s position.
import { arrivals, rosterOf } from "../../../web/ui/chat/roster.ts";
import { assert, assertEquals } from "../../support/assert.ts";
import type { RoomMemberState } from "../../../lib/room/presence.ts";

function roster(names: readonly string[], offline: readonly string[] = []): Map<string, RoomMemberState> {
	const members = new Map<string, RoomMemberState>();
	for (const name of names) members.set(name, { online: !offline.includes(name), away: "" });
	return members;
}

Deno.test("the reader is first, then who is here, each group in collator order", () => {
	const names = [
		"bob",
		"Bob",
		"alice",
		"Émile",
		"emile",
		"zed",
		"Zed",
		"a10",
		"a2",
		"a1",
		"Ångström",
		"carol",
		"mia",
	];
	const offline = ["Zed", "alice"];
	const ordered = rosterOf(roster(names, offline), "carol").rows.map(([name]) => name);
	assertEquals(ordered.length, names.length);
	assertEquals(ordered[0], "carol");
	assertEquals(ordered.slice(-2).sort(), [...offline].sort());
	const collator = new Intl.Collator();
	const here = ordered.slice(1, -2);
	for (let at = 1; at < here.length; at++) {
		assert(collator.compare(here[at - 1], here[at]) <= 0, `${here[at - 1]} was listed before ${here[at]}`);
	}
	assert(
		collator.compare(ordered[ordered.length - 2], ordered[ordered.length - 1]) <= 0,
		"offline names out of order",
	);
});

Deno.test("names no locale orders differently keep one order", () => {
	const names = ["b2", "Carol", "a10", "a2", "Alice", "a1", "Zed", "c", "me"];
	const { rows } = rosterOf(roster(names, ["c"]), "me");
	assertEquals(rows.map(([name]) => name), ["me", "a1", "a10", "a2", "Alice", "b2", "Carol", "Zed", "c"]);
});

Deno.test("the reader leads even when offline, and the order does not depend on arrival", () => {
	const names = ["b", "A", "c", "a", "B"];
	const forward = rosterOf(roster(names, ["c"]), "c").rows.map(([name]) => name);
	const backward = rosterOf(roster([...names].reverse(), ["c"]), "c").rows.map(([name]) => name);
	assertEquals(forward[0], "c");
	assertEquals(forward, backward);
});

Deno.test("only new members in the same room animate, at their sorted positions", () => {
	const empty = { key: "room", members: roster([]) };
	const previous = { key: "room", members: roster(["ada", "bo"]) };
	const { rows } = rosterOf(roster(["dee", "bo", "ada", "cy"], ["bo"]), "cy");
	assertEquals(arrivals(null, "room", rows), [], "first render");
	assertEquals(arrivals(previous, "other", rows), [], "switching rooms");
	assertEquals(arrivals(empty, "room", []), []);
	assertEquals(arrivals(empty, "room", rows), "fill");
	assertEquals(arrivals(previous, "room", rows), [0, 2]);
	const reordered = rosterOf(roster(["ada", "bo"], ["ada"]), "bo");
	assertEquals(reordered.online, 1);
	assertEquals(arrivals(previous, "room", reordered.rows), [], "presence and order changed");
	assertEquals(arrivals(previous, "room", rosterOf(roster(["bo"]), "bo").rows), [], "departure");
	assertEquals(arrivals(previous, null, []), [], "no room");
});
