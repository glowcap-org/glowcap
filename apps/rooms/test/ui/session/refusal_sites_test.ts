// Refusals are tested at the owner that selects them, not just in the catalog.
/// <reference lib="dom" />
import { dirId } from "../../../web/ui/rust/directory_id.ts";
import "../../support/match_media.ts";
import { assert, assertEquals } from "@std/assert";
import { deferred, heldRoom, snapshot, viewer } from "../../support/viewer.ts";
import { fixture } from "../../support/session_acts.ts";
import { failureView, LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { workspaceActs } from "../../../web/ui/session/workspace/workspace_acts.ts";
import { operationsActs } from "../../../web/ui/session/operations/operations.ts";
import { roomActs } from "../../../web/ui/session/rooms/rooms.ts";
import type { RoomActs } from "../../../web/ui/session/acts.ts";
import { SessionHistory } from "../../../web/ui/session/lines/history.ts";
import { planJoinDestination } from "../../../web/ui/state/joining/joining.ts";
import { RoomsTab } from "../../../web/ui/session/tab.ts";
import * as state from "../../../web/ui/state/all.ts";
import { initializeApplication } from "../../support/application.ts";
await initializeApplication();

Deno.test("missing workspace, acquisition and operations authority select catalog refusals", async () => {
	const tab = new RoomsTab();
	const session = viewer({});
	const workspace = workspaceActs(tab, session, () => Promise.resolve());
	const ops = operationsActs(tab, session);
	try {
		for (
			const [request, code] of [
				[() => workspace.exportRoomsState(), "local-workspace-unavailable"],
				[() => session.navigation.select("room"), "local-workspace-unavailable"],
				[() => session.requests.recoverAcquisition("absent"), "local-acquisition-gone"],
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
	const tab = new RoomsTab();
	const current = snapshot();
	current.intent.operations = [{ kind: "diagnostics", handle: { role: "diagnostics", key: "kept" } }];
	const session = viewer({ snapshot: () => Promise.resolve(current), custodyRecipe: () => Promise.resolve(null) });
	await session.readNow();
	const ops = operationsActs(tab, session);
	try {
		const [result] = await Promise.allSettled([ops.readOpsBundle()]);
		assert(result.status === "rejected");
		assertEquals(failureView(result.reason).code, "local-capability-unsavable");
		const room = state.ensureRoom(tab.store, dirId("directory"), "room", { persistId: "lost" });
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
	const tab = new RoomsTab();
	const session = viewer({ snapshot: () => Promise.resolve(snapshot()) });
	const history = new SessionHistory(tab, session, () => {});
	await session.readNow();
	const workspace = workspaceActs(tab, session, () => history.refresh());
	assertEquals(await workspace.retryHistory(), "");
	await history.close();
	assertEquals(await workspace.retryHistory(), refusalText(new LocalRefusal("session-closed")));
	await session.close();
});

Deno.test("publishing a held room without peering access selects its own refusal", async () => {
	const tab = new RoomsTab();
	const current = snapshot();
	current.intent.conversations.push(heldRoom({ id: "held", name: "room", access: "access" }));
	const session = viewer({ snapshot: () => Promise.resolve(current) });
	await session.readNow();
	const room = state.ensureRoom(tab.store, dirId("directory"), "room", { persistId: "held" });
	try {
		assertEquals(
			await operationsActs(tab, session).publishPeeredRoom(room.key, "room"),
			refusalText(new LocalRefusal("operations-access-missing")),
		);
	} finally {
		state.forgetConv(tab.store, room.key);
		await session.close();
	}
});

Deno.test("the join-link command returns the catalog refusal without a second sentence", async () => {
	const { commandPowers } = await import("../../../web/ui/session/command_powers.ts");
	const { roomActs } = await import("../../../web/ui/session/rooms/rooms.ts");
	const tab = new RoomsTab();
	const session = viewer({});
	state.openDir(tab.store, dirId("directory"), "directory");
	const room = state.ensureRoom(tab.store, dirId("directory"), "room", { persistId: "held" });
	const reached: unknown[] = [];
	const powers = commandPowers(
		room,
		tab,
		{
			setTheme() {},
			showRoster() {},
			aboutConversation() {},
			aboutDirectory() {},
			reachFor: ({ address, room }) => reached.push([address?.value, room?.value]),
		},
		session,
		roomActs(tab, session),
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
		state.switchTo(tab.store, room.key);
		assertEquals(await powers.joinLink(link, ""), null);
		assertEquals(reached, [[link, undefined]]);
	} finally {
		await session.close();
	}
});

Deno.test("a room change whose fresh read no longer holds the room is refused as gone", async () => {
	const changes: [string, (rooms: RoomActs, key: string) => Promise<string>][] = [
		["manager", (rooms, key) => rooms.managerRoom(key, "ocapn://manager")],
		["drop manager", (rooms, key) => rooms.dropRoomManager(key, "token")],
		["recover", (rooms, key) => rooms.recoverRoom(key, "")],
	];
	for (const [name, change] of changes) {
		const tab = new RoomsTab();
		const held = snapshot();
		held.intent.conversations.push(heldRoom({ id: "held", name: "room", access: "access", control: "token" }));
		// The page holds the room, and the read a change makes finds it gone.
		const gone = { ...snapshot(), revision: "2" };
		let reads = 0;
		const session = viewer({ snapshot: () => Promise.resolve(reads++ === 0 ? held : gone) });
		await session.readNow();
		const room = state.ensureRoom(tab.store, dirId("directory"), "room", { persistId: "held" });
		try {
			assertEquals(
				await change(roomActs(tab, session), room.key),
				refusalText(new LocalRefusal("room-gone")),
				name,
			);
		} finally {
			state.forgetConv(tab.store, room.key);
			await session.close();
		}
	}
});
for (const verb of ["pickRoom", "a held room", "startDm"] as const) {
	for (const refused of [false, true]) {
		Deno.test(`${verb} settles to whether it opened, refused=${refused}`, async () => {
			const f = fixture();
			const session = f.tab.session!;
			session.requests.direct = () => Promise.resolve("direct");
			session.navigation.select = () =>
				refused ? Promise.reject(new Error("the route broke")) : Promise.resolve();
			const held = state.ensureRoom(f.tab.store, f.id, "held", { persistId: "held" });
			try {
				const opened = await (verb === "startDm" ? f.acts.startDm("bo") : f.acts.pickRoom(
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
