// Refusals are tested at the owner that selects them, not just in the catalog.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { assert, assertEquals } from "@std/assert";
import { deferred, heldRoom, snapshot, viewer } from "../support/managed_viewer.ts";
import { fixture } from "../support/managed_controller.ts";
import { failureView, LocalRefusal, refusalText } from "../../lib/text/failure.ts";
import { managedWorkspaceActions } from "../../web/ui/session/managed/workspace.ts";
import { managedOperations } from "../../web/ui/session/managed/operations/operations.ts";
import { managedRoomActions } from "../../web/ui/session/managed/rooms/rooms.ts";
import type { RoomsRoomController } from "../../web/ui/controller/session.ts";
import { ManagedHistory } from "../../web/ui/session/managed/lines/history.ts";
import { planJoinDestination } from "../../web/ui/rooms/joining.ts";
import { RoomsPage } from "../../web/ui/page.ts";
import * as store from "../../web/ui/store.ts";
import { dirId } from "../../web/ui/rooms/directory.ts";
import { initializeApplication } from "../support/application.ts";
await initializeApplication();

Deno.test("missing workspace, acquisition and operations authority select catalog refusals", async () => {
	const page = new RoomsPage();
	const session = viewer({});
	const workspace = managedWorkspaceActions(page, session, () => Promise.resolve());
	const ops = managedOperations(page, session);
	try {
		for (
			const [request, code] of [
				[() => workspace.exportRoomsState(), "local-workspace-unavailable"],
				[() => session.navigation.select("room"), "local-workspace-unavailable"],
				[() => session.actions.recoverAcquisition("absent"), "local-acquisition-gone"],
			] satisfies [() => Promise<unknown>, string][]
		) {
			const [result] = await Promise.allSettled([request()]);
			assert(result.status === "rejected");
			assertEquals(failureView(result.reason).code, code);
		}
		assertEquals(
			await ops.searchOperator("missing", ""),
			refusalText(new LocalRefusal("operations-access-missing", { cause: "operator" })),
		);
	} finally {
		await session.close();
	}
});

Deno.test("operations refuse an unsavable capability and changed room access", async () => {
	const page = new RoomsPage();
	const current = snapshot();
	current.intent.operations = [{ kind: "diagnostics", handle: { role: "diagnostics", key: "kept" } }];
	const session = viewer({ snapshot: () => Promise.resolve(current), custodyRecipe: () => Promise.resolve(null) });
	await session.readNow();
	const ops = managedOperations(page, session);
	try {
		const [result] = await Promise.allSettled([ops.readOpsBundle()]);
		assert(result.status === "rejected");
		assertEquals(failureView(result.reason).code, "local-capability-unsavable");
		const room = store.ensureRoom(page.projection, dirId("directory"), "room", { persistId: "lost" });
		assertEquals(
			await ops.publishPeeredRoom(room.key, "room"),
			refusalText(new LocalRefusal("room-access-changed")),
		);
	} finally {
		await session.close();
	}
});

Deno.test("an invalid room link asks for a room entry", () => {
	let refusal: unknown;
	try {
		planJoinDestination({ address: "ocapn://x.tcp/s/!", room: "room" });
	} catch (error) {
		refusal = error;
	}
	assertEquals(failureView(refusal).code, "local-not-room-entry");
});

for (const action of ["complete", "acquire", "retry"]) {
	Deno.test(`a retired receipt refuses ${action} through the catalog`, async () => {
		const session = viewer({
			snapshot: () => Promise.resolve(snapshot()),
			prepareCommand: () =>
				Promise.resolve({
					submit: () => Promise.resolve({ status: "committed" }),
					status: () => Promise.resolve("committed"),
					free() {},
				}),
		});
		const operation = await session.command("operations", [], "retired");
		session.finish(operation);
		let error: unknown;
		try {
			if (action === "complete") await operation.complete(() => Promise.resolve());
			else if (action === "acquire") await operation.acquire(snapshot(), []);
			else await operation.retryAcquisition();
		} catch (caught) {
			error = caught;
		}
		assertEquals(failureView(error).code, "local-receipt-retired");
		await session.close();
	});
}

Deno.test("an acquisition returning after receipt close frees its custody and refuses", async () => {
	const prepared = deferred<{ submit(): Promise<unknown>; free(): void }>();
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		prepareCommand: () =>
			Promise.resolve({
				submit: () => Promise.resolve({ status: "committed" }),
				status: () => Promise.resolve("committed"),
				prepareResultAcquisition: () => prepared.promise,
				free() {},
			}),
	});
	const operation = await session.command("operations", [], "closing");
	const acquired = operation.acquire(snapshot(), []);
	const closing = operation.close();
	let freed = 0;
	prepared.resolve({
		submit: () => {
			throw new Error("late acquisition must not submit");
		},
		free() {
			freed++;
		},
	});
	const [result] = await Promise.allSettled([acquired]);
	await closing;
	assert(result.status === "rejected");
	assertEquals(failureView(result.reason).code, "local-receipt-retired");
	assertEquals(freed, 1);
	await session.close();
});

Deno.test("Settings history retry delegates to the history owner and reports closure", async () => {
	const page = new RoomsPage();
	const session = viewer({ snapshot: () => Promise.resolve(snapshot()) });
	const history = new ManagedHistory(page, session, () => {});
	await session.readNow();
	const workspace = managedWorkspaceActions(page, session, () => history.refresh());
	assertEquals(await workspace.retryHistory(), "");
	await history.close();
	assertEquals(await workspace.retryHistory(), refusalText(new LocalRefusal("session-closed")));
	await session.close();
});

Deno.test("publishing a held room without peering access selects its own refusal", async () => {
	const page = new RoomsPage();
	const current = snapshot();
	current.intent.conversations.push(heldRoom({ id: "held", name: "room", access: "access" }));
	const session = viewer({ snapshot: () => Promise.resolve(current) });
	await session.readNow();
	const room = store.ensureRoom(page.projection, dirId("directory"), "room", { persistId: "held" });
	try {
		assertEquals(
			await managedOperations(page, session).publishPeeredRoom(room.key, "room"),
			refusalText(new LocalRefusal("operations-access-missing")),
		);
	} finally {
		store.forgetConv(page.projection, room.key);
		await session.close();
	}
});

Deno.test("the join-link command returns the catalog refusal without a second sentence", async () => {
	const { managedCommandPowers } = await import("../../web/ui/session/managed/commands.ts");
	const { managedRoomActions } = await import("../../web/ui/session/managed/rooms/rooms.ts");
	const page = new RoomsPage();
	const session = viewer({});
	store.openDir(page.projection, dirId("directory"), "directory");
	const room = store.ensureRoom(page.projection, dirId("directory"), "room", { persistId: "held" });
	const reached: unknown[] = [];
	const powers = managedCommandPowers(
		room,
		page,
		{
			setTheme() {},
			showRoster() {},
			aboutConversation() {},
			aboutDirectory() {},
			reachFor: ({ address, room }) => reached.push([address?.value, room?.value]),
		},
		session,
		managedRoomActions(page, session),
		() => Promise.resolve(),
		() => Promise.resolve(""),
		() => Promise.reject(new Error("no link is entered")),
	);
	try {
		assertEquals(await powers.joinLink("not a room link", "room"), refusalText(new LocalRefusal("not-room-entry")));
		// Nobody has a name on the link's server or on this one, so nothing is
		// entered and the join card asks.
		const link = `ocapn://${"ab".repeat(32)}.iroh/s/YQ`;
		assertEquals(await powers.joinLink(link, ""), refusalText(new LocalRefusal("name-needed")));
		assertEquals(reached, []);
		store.switchTo(page.projection, room.key);
		assertEquals(await powers.joinLink(link, ""), null);
		assertEquals(reached, [[link, undefined]]);
	} finally {
		await session.close();
	}
});

Deno.test("a room change whose fresh read no longer holds the room is refused as gone", async () => {
	const changes: [string, (rooms: RoomsRoomController, key: string) => Promise<string>][] = [
		["manager", (rooms, key) => rooms.managerRoom(key, "ocapn://manager")],
		["drop manager", (rooms, key) => rooms.dropRoomManager(key, "token")],
		["recover", (rooms, key) => rooms.recoverRoom(key, "")],
	];
	for (const [name, change] of changes) {
		const page = new RoomsPage();
		const held = snapshot();
		held.intent.conversations.push(heldRoom({ id: "held", name: "room", access: "access", control: "token" }));
		// The page holds the room, and the read a change makes finds it gone.
		const gone = { ...snapshot(), revision: "2" };
		let reads = 0;
		const session = viewer({ snapshot: () => Promise.resolve(reads++ === 0 ? held : gone) });
		await session.readNow();
		const room = store.ensureRoom(page.projection, dirId("directory"), "room", { persistId: "held" });
		try {
			assertEquals(
				await change(managedRoomActions(page, session), room.key),
				refusalText(new LocalRefusal("room-gone")),
				name,
			);
		} finally {
			store.forgetConv(page.projection, room.key);
			await session.close();
		}
	}
});
for (const verb of ["pickRoom", "a held room", "startDm"] as const) {
	for (const refused of [false, true]) {
		Deno.test(`${verb} settles to whether it opened, refused=${refused}`, async () => {
			const f = fixture();
			const session = f.page.managedSession!;
			session.actions.direct = () => Promise.resolve("direct");
			session.navigation.select = () =>
				refused ? Promise.reject(new Error("the route broke")) : Promise.resolve();
			const held = store.ensureRoom(f.page.projection, f.id, "held", { persistId: "held" });
			try {
				const opened = await (verb === "startDm" ? f.controller.startDm("bo") : f.controller.pickRoom(
					f.id,
					verb === "pickRoom" ? "created" : "held",
					verb === "pickRoom" ? undefined : held.key,
				));
				// A held room shows at the press, whether or not the session keeps the choice.
				assertEquals(opened, verb === "a held room" || !refused);
			} finally {
				await session.openings.close();
				f.close();
			}
		});
	}
}
