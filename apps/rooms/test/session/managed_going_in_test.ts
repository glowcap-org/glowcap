// Going into a room this session already holds: what is asked of the session
// for each state the room can be in, and what a refusal leaves behind.
import { assertEquals } from "../assert.ts";
import { heldRoom } from "../support/managed_viewer.ts";
import { fixture } from "../support/managed_controller.ts";
import type { RoomIntent } from "../../web/ui/session/managed/model.ts";
import { type RoomMembership, watcherRefused } from "../../web/ui/rooms/conversation.ts";
import { INVITATION_ENDED } from "../../lib/error_codes.ts";
const store = await import("../../web/ui/store.ts");
const { goInto } = await import("../../web/ui/session/managed/rooms/going_in.ts");
const { membershipStatus } = await import("../../web/ui/session/managed/rooms/membership_status.ts");

const seat = "1.1";
const LISTED = {
	id: "listing",
	name: "garden",
	kind: "local",
	offers: "participant",
	count: 0,
	origin: "",
	proof: "local",
} as const;
const JOINED: RoomMembership = { state: "joined" };
const cases: {
	readonly what: string;
	readonly row: Partial<RoomIntent>;
	readonly membership: RoomMembership;
	readonly watching?: boolean;
	readonly does: readonly string[];
}[] = [
	{
		what: "one joined already is left as it is",
		row: { seat, reconnect: "requested" },
		membership: JOINED,
		does: [],
	},
	{
		what: "one being watched is joined by asking anew",
		row: { seat, watching: true, reconnect: "watching" },
		membership: JOINED,
		does: ["replace joining"],
	},
	{
		what: "a refused join from watching is tried again",
		row: { seat, watching: true, reconnect: "joining" },
		membership: JOINED,
		does: ["retry"],
	},
	{
		what: "one held under no name is asked for again as it was",
		row: { seat, watching: true, reconnect: "requested" },
		membership: JOINED,
		does: ["retry"],
	},
	{
		what: "a joined one goes back to being watched",
		row: { seat, reconnect: "requested" },
		membership: JOINED,
		watching: true,
		does: ["replace watching"],
	},
	{
		what: "one its reader was asked out of is asked for again",
		row: { reconnect: "manual" },
		membership: { state: "unavailable", issue: "You were asked to leave." },
		does: ["replace requested"],
	},
	{
		what: "one whose invitation was spent goes in through its listing",
		row: { reconnect: "requested" },
		membership: { state: "unavailable", issue: "Spent.", stopped: INVITATION_ENDED },
		does: ["replace requested listing"],
	},
	{
		what: "so does one its reader still watches",
		row: { seat, watching: true, reconnect: "joining" },
		membership: { state: "joined", refused: { issue: "Spent.", code: INVITATION_ENDED } },
		does: ["replace joining listing"],
	},
];
for (const { what, row, membership, watching, does } of cases) {
	Deno.test(`going into a held room: ${what}`, async () => {
		await using f = fixture([LISTED]);
		const { projection } = f.page;
		f.current.intent.conversations.push(heldRoom({ id: "room", name: "garden", directory: f.id, ...row }));
		const room = store.ensureRoom(projection, f.id, "garden", { persistId: "room" });
		store.setRoomMembership(projection, room.key, membership);
		const did: string[] = [];
		f.session.actions.retryMembership = () => {
			did.push("retry");
			return Promise.resolve();
		};
		f.session.actions.replace = (next) => {
			const [asked] = next.intent.conversations;
			if (asked.kind === "room") did.push(["replace", asked.reconnect, asked.publication ?? ""].join(" ").trim());
			return Promise.resolve();
		};
		await goInto(projection, f.session, "room", watching);
		assertEquals(did, does);
	});
}

Deno.test("a refused join leaves a watcher watching with the reason, until it is tried again", async () => {
	await using f = fixture();
	const { projection } = f.page;
	const room = store.ensureRoom(projection, f.id, "garden", { persistId: "room" });
	store.setRoomMembership(projection, room.key, JOINED);
	const update = membershipStatus(projection, () => {});
	const read = () => {
		const conv = store.getConv(projection, room.key);
		return conv?.type === "room" ? [conv.membership.state, watcherRefused(conv) !== ""] : null;
	};
	const failure = { status: -12, reason: "taken", code: "nick-taken", detail: "taken" } as const;
	update({ failures: [{ target: { kind: "room", id: "room" }, reason: "taken", failure, stands: true }] });
	assertEquals(read(), ["joined", true]);
	update({ failures: [] });
	assertEquals(read(), ["joined", false]);
});

Deno.test("reaching a directory under no name says when it does not answer", async () => {
	await using f = fixture();
	const { projection } = f.page;
	store.openDir(projection, f.id, f.route);
	store.patchDir(projection, f.id, { session: "disconnected", nick: "" });
	const redialed: string[] = [];
	f.session.actions.retryMembership = (id) => {
		redialed.push(id);
		queueMicrotask(() => store.patchDir(projection, f.id, { session: "disconnected" }));
		return Promise.resolve();
	};
	const said = await f.controller.reachDirectory(f.route, { kind: "none" });
	assertEquals([redialed, said !== ""], [[f.id], true]);
});
