// IRC store projection carries bridge facets, seat progress, and network-scoped identity into room state.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import "../../../support/browser_application.ts";
import { assert } from "../../../support/assert.ts";

const state = await import("../../../../web/ui/state/all.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { ActivityRosters } = await import("../../../../web/ui/session/rooms/rosters.ts");
const { changedRoomPresentation } = await import("../../../../web/ui/session/rooms/room_presentation.ts");
const { room: intent } = await import("../state_writer/fixture.ts");

Deno.test("file authority and the bridge’s message policy arrive independently", () => {
	const store = new state.RoomsStore();
	const row = intent();
	const dir = dirId(row.directory);
	const room = state.ensureRoom(store, dir, row.name, { persistId: row.name });
	state.setCarries(store, room.key, { previews: false, typing: false });
	const bridged = state.getConv(store, room.key);
	assert(bridged?.type === "room" && !bridged.grants.has("files"), "the room started with file access");
	assert(bridged.carries?.previews === false && bridged.carries.typing === false, "the bridge policy was lost");
	const granted = changedRoomPresentation(bridged, { ...row, files: "files" }, null, false);
	assert(
		granted != null && granted.grants.has("files") && granted.carries === bridged.carries,
		"granting files changed the bridge policy",
	);
	state.put(store, granted);
	state.setCarries(store, room.key, { previews: true, typing: true });
	const current = state.getConv(store, room.key);
	assert(
		current?.type === "room" && current.carries?.previews && current.grants.has("files"),
		"changing the policy lost file access",
	);
	const revoked = changedRoomPresentation(current, row, null, false);
	assert(revoked != null && !revoked.grants.has("files"), "the removed files facet remained available");
	state.forgetConv(store, room.key);
	assert(
		state.ensureRoom(store, dir, row.name, { persistId: row.name }).carries === undefined,
		"a new conversation inherited the old policy",
	);
});

Deno.test("IRC seat changes keep one roster entry until the next roster replaces it", () => {
	const store = new state.RoomsStore();
	const room = state.ensureRoom(store, dirId("irc-seat-state"), "bridge", { persistId: "bridge" });
	const rosters = new ActivityRosters(store);
	const roster = { kind: "roster" as const, names: ["alice", "irc/bo"] };
	rosters.apply(room.key, roster, false);
	for (const standing of ["connecting", "linked", "failed", "rooms"] as const) {
		rosters.apply(room.key, {
			kind: "seat",
			name: "alice",
			state: standing,
			nick: "alice_irc",
			network: "Libera",
			badge: "SEAT",
			said: `seat ${standing}`,
		}, false);
		const members = state.membersOf(store, room.key);
		assert(
			members.size === 2 && members.get("alice")?.seat?.state === standing,
			"a seat update changed the roster or lost its state",
		);
		assert(members.get("alice")?.seat?.nick === "alice_irc", "the IRC nick was lost");
	}
	rosters.apply(room.key, roster, false);
	assert(state.membersOf(store, room.key).get("alice")?.seat === undefined, "the new roster kept a stale seat");
});
