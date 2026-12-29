// Naming a room: the conversation this session already has in it comes first.
import { assertEquals } from "../assert.ts";
import { heldRoom, snapshot, viewer } from "../support/managed_viewer.ts";
import { enterNamedRoom } from "../../web/ui/session/managed/named_room.ts";
import { dirId } from "../../web/ui/directory.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";

Deno.test("a peered room already open is opened again, and a room listed at home asks nothing first", async () => {
	const current = snapshot();
	current.intent.directories.push({
		id: "dir",
		access: "access",
		home: true,
		nick: "",
		nickAllocation: "exact",
		standing: null,
	});
	let kind: "local" | "foreign" = "foreign", standing: string | undefined = "held", peered = false;
	const asked: string[] = [], prepared: string[] = [];
	const session = viewer({
		snapshot: () => Promise.resolve(current),
		directoryReader: () =>
			Promise.resolve({
				namedRooms: () => Promise.resolve([{ id: "listing", name: "annex-here", kind, offers: "participant" }]),
				free() {},
			}),
		standingInListed: (_directory: string, publication: string) => {
			asked.push(publication);
			return Promise.resolve(standing);
		},
	});
	session.actions.publicRoom = (_directory, name) => {
		prepared.push(name);
		return Promise.resolve("joined");
	};
	const enter = async () => {
		const opened: string[] = [], already: string[] = [];
		await session.openings.run((opening) => {
			opening.select = (id) => {
				opened.push(id);
				return Promise.resolve();
			};
			return enterNamedRoom(session, dirId("dir"), "annex-here", OPEN_ROOM_POLICY, opening, {
				peered: () => peered,
				already: (id) => already.push(id),
			});
		});
		return { opened, already };
	};
	await session.readNow();
	assertEquals(await enter(), { opened: ["held"], already: ["held"] });
	assertEquals(prepared, [], "a second membership would end the one held");
	standing = undefined;
	assertEquals(await enter(), { opened: ["joined"], already: [] });
	assertEquals(asked, ["listing", "listing"]);
	kind = "local";
	assertEquals(await enter(), { opened: ["joined"], already: [] });
	assertEquals(asked.length, 2, "an ordinary join waited on a question");
	current.intent.conversations.push(heldRoom());
	peered = true;
	await session.readNow();
	standing = "held";
	assertEquals(
		await enter(),
		{ opened: ["held"], already: ["held"] },
		"the room is held through a listing elsewhere",
	);
});
