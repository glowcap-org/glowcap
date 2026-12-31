// IRC store projection carries bridge facets, seat progress, and network-scoped identity into room state.
/// <reference lib="dom" />
import "../support/match_media.ts";
import "../support/browser_application.ts";
import { assert } from "../assert.ts";

const store = await import("../../web/ui/store.ts");
const { dirId } = await import("../../web/ui/rooms/directory.ts");
const { ActivityRosters } = await import("../../web/ui/session/managed/rooms/rosters.ts");
const { changedRoomPresentation } = await import("../../web/ui/session/managed/rooms/room_presentation.ts");
const { room: intent } = await import("../session/managed_projection/fixture.ts");

Deno.test("file authority and the bridge’s message policy arrive independently", () => {
	const projection = new store.PageProjection();
	const row = intent();
	const dir = dirId(row.directory);
	const room = store.ensureRoom(projection, dir, row.name, { persistId: row.name });
	store.setCarries(projection, room.key, { previews: false, typing: false });
	const bridged = store.getConv(projection, room.key);
	assert(bridged?.type === "room" && !bridged.grants.has("files"), "the room started with file access");
	assert(bridged.carries?.previews === false && bridged.carries.typing === false, "the bridge policy was lost");
	const granted = changedRoomPresentation(bridged, { ...row, files: "files" }, null, false);
	assert(
		granted != null && granted.grants.has("files") && granted.carries === bridged.carries,
		"granting files changed the bridge policy",
	);
	store.put(projection, granted);
	store.setCarries(projection, room.key, { previews: true, typing: true });
	const current = store.getConv(projection, room.key);
	assert(
		current?.type === "room" && current.carries?.previews && current.grants.has("files"),
		"changing the policy lost file access",
	);
	const revoked = changedRoomPresentation(current, row, null, false);
	assert(revoked != null && !revoked.grants.has("files"), "the removed files facet remained available");
	store.forgetConv(projection, room.key);
	assert(
		store.ensureRoom(projection, dir, row.name, { persistId: row.name }).carries === undefined,
		"a new conversation inherited the old policy",
	);
});

Deno.test("IRC seat changes keep one roster entry until the next roster replaces it", () => {
	const projection = new store.PageProjection();
	const room = store.ensureRoom(projection, dirId("irc-seat-state"), "bridge", { persistId: "bridge" });
	const rosters = new ActivityRosters(projection);
	const roster = { kind: "roster" as const, names: ["alice", "irc/bo"] };
	rosters.apply(room.key, roster, false);
	for (const state of ["connecting", "linked", "failed", "rooms"] as const) {
		rosters.apply(room.key, {
			kind: "seat",
			name: "alice",
			state,
			nick: "alice_irc",
			network: "Libera",
			badge: "SEAT",
			said: `seat ${state}`,
		}, false);
		const members = store.membersOf(projection, room.key);
		assert(
			members.size === 2 && members.get("alice")?.seat?.state === state,
			"a seat update changed the roster or lost its state",
		);
		assert(members.get("alice")?.seat?.nick === "alice_irc", "the IRC nick was lost");
	}
	rosters.apply(room.key, roster, false);
	assert(store.membersOf(projection, room.key).get("alice")?.seat === undefined, "the new roster kept a stale seat");
});
