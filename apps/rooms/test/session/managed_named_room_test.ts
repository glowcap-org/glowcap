// Naming a room: the conversation this session already has in it comes first.
import { LocalRefusal } from "../../lib/text/failure.ts";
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
				watch: false,
				named: () => Promise.resolve(),
				peered: () => peered,
				standing: (id, elsewhere) => {
					if (elsewhere) already.push(id);
					return opening.select(id);
				},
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

// Watching takes no name and makes no room, a room picked by its name alone is
// made when nobody has, and only what joins or makes one asks for a name.
Deno.test("a name is asked for only to join a room or make one", async () => {
	const current = snapshot();
	current.intent.directories.push({
		id: "dir",
		access: "access",
		source: "source",
		home: true,
		nick: "",
		nickAllocation: "exact",
		standing: null,
	});
	let listed = true;
	const did: string[] = [];
	const session = viewer({
		snapshot: () => Promise.resolve(current),
		directoryReader: () =>
			Promise.resolve({
				namedRooms: () =>
					Promise.resolve(
						listed ? [{ id: "listing", name: "garden", kind: "local", offers: "observer" }] : [],
					),
				free() {},
			}),
	});
	session.actions.publicRoom = (_directory, _name, _publication, reconnect) => {
		did.push(reconnect);
		return Promise.resolve("room");
	};
	session.actions.createRoom = () => {
		did.push("made");
		return Promise.resolve("room");
	};
	const named = () => {
		did.push("named");
		return Promise.resolve();
	};
	const enter = async (watch: boolean, asks: (() => Promise<void>) | null) => {
		did.length = 0;
		await session.openings.run((opening) => {
			opening.select = () => Promise.resolve();
			return enterNamedRoom(session, dirId("dir"), "garden", OPEN_ROOM_POLICY, opening, {
				watch,
				named: asks,
				peered: () => false,
				standing: () => Promise.resolve(),
			});
		}).catch((error) => did.push(LocalRefusal.is(error, "room-not-made") ? "refused" : String(error)));
		return [...did];
	};
	await session.readNow();
	assertEquals(await enter(true, null), ["watching"]);
	assertEquals(await enter(true, named), ["watching"]);
	assertEquals(await enter(false, named), ["named", "requested"]);
	listed = false;
	assertEquals(await enter(true, null), ["refused"]);
	assertEquals(await enter(true, named), ["named", "made"]);
	assertEquals(await enter(false, named), ["named", "made"]);
});
