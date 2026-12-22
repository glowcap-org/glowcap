// Production join gestures reuse exact directory custody and classify room
// links before invoking any directory acquisition.
/// <reference lib="dom" />
import { assert, assertEquals } from "../assert.ts";
import { deferred, viewer } from "../support/managed_viewer.ts";
import { completeResult } from "../../web/ui/session/managed/completion.ts";
import { type ManagedOperation } from "../../web/ui/session/managed/operation.ts";
import { ResultRecipe } from "../../web/ui/session/managed/result_recipe.ts";
import type { ManagedHistory } from "../../web/ui/session/managed/history.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import { fixture } from "../support/managed_controller.ts";
import { NO_SERVER, ROOM_EXISTS, RoomsError } from "../../lib/error_codes.ts";
const { createRoomsBrowserController } = await import("../../web/ui/controller/create_browser.ts");
const { createManagedController } = await import("../../web/ui/session/managed/controller.ts");
const { presentationFiles } = await import("../../web/ui/session/managed/files.ts");
const store = await import("../../web/ui/store.ts");
const { rememberJoinRefusal } = await import("../../web/ui/admission_feedback.ts");
const { addressFields, joinAddressHolds } = await import("../../web/ui/route_address.ts");
const { privateRoomPolicy } = await import("../../web/ui/room_policy.ts");
for (const line of ["introducing", "live", "closed"] as const) {
	Deno.test(`direct rail close removes the same conversation as confirmed Close, line=${line}`, async () => {
		const f = fixture();
		store.openDir(f.page.projection, f.id, f.route);
		const dm = {
			...store.restoreDm(f.page.projection, f.id, "guest-2", "peer-registration", "saved", false)!,
			line,
		};
		store.put(f.page.projection, dm);
		try {
			// The rail targets its own row even while another conversation is open.
			store.switchTo(f.page.projection, store.ensureDirectory(f.page.projection, f.id).key);
			await f.controller.closeDm(dm);
			assertEquals(f.calls, [["leaveConversation", ["saved"]]]);
			store.switchTo(f.page.projection, dm.key);
			await f.controller.endConv();
			assertEquals(f.calls[1], f.calls[0]);
		} finally {
			f.close();
		}
	});
}
for (const superseded of [false, true]) {
	Deno.test(`direct reconnect retains peer identity and respects newer navigation, superseded=${superseded}`, async () => {
		const f = fixture();
		store.openDir(f.page.projection, f.id, f.route);
		const dm = store.restoreDm(f.page.projection, f.id, "bob", "original-registration", "saved", true)!;
		const entered = deferred<void>();
		const registered = deferred<void>();
		const session = f.page.managedSession!;
		session.directoryRegistered = () => {
			entered.resolve();
			return registered.promise;
		};
		session.actions.direct = (...args) => {
			assertEquals(args.slice(0, 4), [f.id, "bob", false, "original-registration"]);
			return Promise.resolve("saved");
		};
		try {
			const reconnect = f.controller.recoverDm(dm.key);
			await entered.promise;
			if (superseded) session.openings.dismiss();
			registered.resolve();
			assertEquals(await reconnect, "");
			assertEquals(f.calls.filter(([name]) => name === "select"), superseded ? [] : [["select", ["saved"]]]);
		} finally {
			registered.resolve();
			await session.openings.close();
			f.close();
		}
	});
}
Deno.test("naming a room on a directory still registering reads its listing only once registered", async () => {
	// After a reload the home directory is reconnecting while the rail already
	// offers its room field. A listing read before the directory registered
	// answers broken, so the pick holds for the registration first.
	const f = fixture();
	store.openDir(f.page.projection, f.id, f.route);
	const session = f.page.managedSession!;
	const asked = deferred<void>();
	const registered = deferred<void>();
	session.directoryRegistered = (original) => {
		assertEquals(original.id, f.id);
		asked.resolve();
		return registered.promise;
	};
	try {
		const pick = f.controller.pickRoom(f.id, "new-room");
		await asked.promise;
		assertEquals(f.calls, []);
		registered.resolve();
		await pick;
		assertEquals(f.calls.slice(0, 2), [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		registered.resolve();
		await session.openings.close();
		f.close();
	}
});
Deno.test("showing the current address preserves a pending room acquisition; leaving it supersedes selection", async () => {
	const f = fixture();
	const prior = Object.getOwnPropertyDescriptor(globalThis, "location");
	const priorDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
	Object.defineProperty(globalThis, "location", {
		configurable: true,
		value: { pathname: "/directory", search: "", hash: "#dir=held" },
	});
	Object.defineProperty(globalThis, "document", { configurable: true, value: { baseURI: "https://rooms.test/" } });
	let active = "/directory#dir=held";
	const navigated: string[] = [];
	const openings = f.page.managedSession!.openings;
	const release = deferred<void>();
	const selected: boolean[] = [];
	const pending = openings.run(async (attempt) => {
		await release.promise;
		selected.push(!attempt.signal.aborted);
	});
	try {
		const browser = createRoomsBrowserController(
			f.page,
			(path) => {
				navigated.push(path);
				// A fresh arrival at the directory supersedes acquisition.
				openings.dismiss();
			},
			() => active,
			() => Promise.reject(new Error("unexpected workspace open")),
		);
		await browser.showActiveConversation(Promise.resolve());
		assertEquals(navigated, []);
		release.resolve();
		await pending;
		assertEquals(selected, [true]);
		active = "/directory#dir=other";
		await browser.showActiveConversation(Promise.resolve());
		assertEquals(navigated, [active]);
	} finally {
		release.resolve();
		await pending;
		if (prior != null) Object.defineProperty(globalThis, "location", prior);
		else Reflect.deleteProperty(globalThis, "location");
		if (priorDocument != null) Object.defineProperty(globalThis, "document", priorDocument);
		else Reflect.deleteProperty(globalThis, "document");
		f.close();
	}
});
for (const verb of ["pickRoom", "openManagedRoom", "startDm"] as const) {
	Deno.test(`managed ${verb} returns completion of selection`, async () => {
		const f = fixture();
		const entered = deferred<void>();
		const release = deferred<void>();
		const session = f.page.managedSession!;
		session.actions.direct = () => Promise.resolve("direct");
		session.navigation.select = () => {
			entered.resolve();
			return release.promise;
		};
		const selecting = verb === "startDm"
			? f.controller.startDm("bo")
			: verb === "pickRoom"
			? f.controller.pickRoom(f.id, "created")
			: f.controller.openManagedRoom(f.id, "created", { entry: "open", visibility: "listed", speaking: "open" });
		try {
			assert(selecting instanceof Promise, `${verb} discarded selection completion`);
			let finished = false;
			void selecting.then(() => finished = true);
			await entered.promise;
			assertEquals(finished, false);
			release.resolve();
			await selecting;
			assertEquals(finished, true);
		} finally {
			release.resolve();
			await selecting;
			f.close();
		}
	});
}
for (const superseded of ["none", "conversation", "arrival"] as const) {
	Deno.test(`Operations waits for conversation selection and fences late acknowledgment, superseded=${superseded}`, async () => {
		const f = fixture();
		const priorLocation = Object.getOwnPropertyDescriptor(globalThis, "location");
		const priorHistory = Object.getOwnPropertyDescriptor(globalThis, "history");
		const priorDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
		const history = { state: { key: "operations-arrival" } };
		Object.defineProperty(globalThis, "location", { configurable: true, value: { pathname: "/ops", search: "" } });
		Object.defineProperty(globalThis, "document", {
			configurable: true,
			value: { baseURI: "https://rooms.test/" },
		});
		Object.defineProperty(globalThis, "history", { configurable: true, value: history });
		let active = "/directory";
		const navigated: string[] = [];
		const release = deferred<void>();
		const browser = createRoomsBrowserController(
			f.page,
			(path) => navigated.push(path),
			() => active,
			() => Promise.reject(new Error("unexpected workspace open")),
		);
		const showing = browser.showActiveConversation(release.promise);
		try {
			assertEquals(navigated, []);
			if (superseded === "conversation") {
				active = "/room/newer";
				await browser.showActiveConversation(Promise.resolve());
			} else if (superseded === "arrival") history.state.key = "newer-operations-arrival";
			active = "/room/created";
			release.resolve();
			await showing;
			assertEquals(
				navigated,
				superseded === "none" ? [active] : superseded === "conversation" ? ["/room/newer"] : [],
			);
		} finally {
			release.resolve();
			await showing;
			if (priorLocation != null) Object.defineProperty(globalThis, "location", priorLocation);
			else Reflect.deleteProperty(globalThis, "location");
			if (priorHistory != null) Object.defineProperty(globalThis, "history", priorHistory);
			else Reflect.deleteProperty(globalThis, "history");
			if (priorDocument != null) Object.defineProperty(globalThis, "document", priorDocument);
			else Reflect.deleteProperty(globalThis, "document");
			f.close();
		}
	});
}
Deno.test("managed name join reads the directory and retains an existing local publication before discovery arrives", async () => {
	const f = fixture([{
		id: "exact-local-publication",
		name: "lobby",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: "participant",
	}]);
	try {
		assertEquals(await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" }), {
			ok: true,
		});
		assertEquals(f.calls, [
			["directoryReader", f.id],
			["freeReader"],
			["publicRoom", f.id, "lobby", "exact-local-publication"],
			["select", ["room"]],
		]);
	} finally {
		f.close();
	}
});
Deno.test("managed rail naming creates an absent room through authoritative directory lookup", async () => {
	const f = fixture();
	try {
		f.controller.pickRoom(f.id, "new-room");
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(f.calls.slice(0, 2), [["directoryReader", f.id], ["freeReader"]]);
		assertEquals(f.calls[2].slice(0, 3), ["createRoom", f.id, "new-room"]);
		assertEquals(f.calls[3], ["select", ["room"]]);
		assertEquals(f.readsOutside(), 0, "the listing is read inside the link's request");
	} finally {
		f.close();
	}
});

for (const kind of ["private", "link"] as const) {
	Deno.test(`retrying a refused ${kind} join asks for exactly that join again`, async () => {
		const f = fixture();
		const asked: unknown[][] = [];
		const acquire = (...args: unknown[]) => {
			asked.push(args.slice(0, 4));
			return asked.length === 1
				? Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory"))
				: Promise.resolve("room");
		};
		f.page.managedSession!.actions.createRoom = acquire;
		f.page.managedSession!.actions.roomLink = acquire;
		try {
			const joined = await f.controller.join(
				kind === "private"
					? { room: "plans", address: "", policy: privateRoomPolicy() }
					: { room: "plans", address: "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ" },
				{ kind: "exact", name: "ada" },
			);
			assertEquals(joined.ok, false);
			const [refused, ...others] = f.page.projection.get().refusedJoins.values();
			assertEquals([refused.room, others.length], ["plans", 0]);
			await new Promise((resolve) => setTimeout(resolve, 5));
			await f.controller.retryJoin(refused);
			assertEquals(asked.length, 2);
			assertEquals(asked[1].slice(0, 3), asked[0].slice(0, 3));
			assertEquals(f.page.projection.get().actionRefusals.size, 0);
			assertEquals(f.page.projection.get().refusedJoins.size, 0);
		} finally {
			await f.page.managedSession!.openings.close();
			f.close();
		}
	});
}
for (const ending of ["superseded", "broken"] as const) {
	Deno.test(`a ${ending} retry keeps the refused join and what the card holds`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const entered = deferred<void>();
		let tries = 0;
		f.page.managedSession!.actions.createRoom = (...args: unknown[]) => {
			tries += 1;
			if (tries === 1) {
				return Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory"));
			}
			entered.resolve();
			if (ending === "broken") return Promise.reject(new Error("the route broke"));
			const { signal } = args[3] as { signal: AbortSignal };
			return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
		};
		const answers = { room: "plans", nick: "ada", roomPreset: "private" as const };
		const kept = () => [...projection.get().refusedJoins.values()][0];
		try {
			store.editJoin(projection, answers);
			await f.controller.join(
				{ room: "plans", address: "", policy: privateRoomPolicy() },
				{ kind: "exact", name: "ada" },
			);
			const refused = kept();
			await new Promise((resolve) => setTimeout(resolve, 5));
			const retry = f.controller.retryJoin(refused);
			await entered.promise;
			if (ending === "superseded") f.page.managedSession!.openings.dismiss();
			await retry;
			assertEquals(kept().asked, refused.asked, "it can be asked for again");
			assertEquals(kept().text === refused.text, ending === "superseded", "and says what broke it last");
			const { room, nick, roomPreset } = store.answers(projection);
			assertEquals([room.value, nick.value, roomPreset.value], ["plans", "ada", "private"]);
			assertEquals(projection.get().toasts.length, 0);
		} finally {
			await f.page.managedSession!.openings.close();
			f.close();
		}
	});
}
for (const stage of ["registration", "listing", "snapshot"] as const) {
	Deno.test(`a retry given up during the ${stage} keeps the refused join`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const session = f.page.managedSession!;
		session.actions.createRoom = () =>
			Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory"));
		try {
			await f.controller.join(
				{ room: "plans", address: "", policy: privateRoomPolicy() },
				{ kind: "exact", name: "ada" },
			);
			const [refused] = projection.get().refusedJoins.values();
			await new Promise((resolve) => setTimeout(resolve, 5));
			let gaveUp = 0;
			const giveUp = () => {
				gaveUp += 1;
				session.openings.dismiss();
			};
			session.actions.createRoom = () =>
				Promise.reject(new Error("a room was made after the retry was given up"));
			if (stage === "registration") {
				// Reaching the directory waits for it first, then entering the room.
				let waits = 0;
				session.directoryRegistered = () => Promise.resolve(++waits === 2 ? giveUp() : undefined);
			} else if (stage === "listing") {
				const request = session.request;
				session.request =
					((call, ...rest) => (giveUp(), request.call(session, call, ...rest))) as typeof request;
			} else {
				session.readBeforeSending = () => (giveUp(), Promise.resolve(f.current));
			}
			await f.controller.retryJoin(refused);
			await session.openings.close();
			assert(gaveUp > 0, "the retry never reached the stage");
			assertEquals([...projection.get().refusedJoins.values()], [refused]);
			assertEquals(projection.get().toasts.length, 0);
		} finally {
			f.close();
		}
	});
}
for (const way of ["the row", "the card", "the directory"] as const) {
	Deno.test(`leaving by ${way} forgets the join refused there before`, async () => {
		const f = fixture();
		const { projection } = f.page;
		store.openDir(projection, f.id, f.route);
		const limited = new RoomsError("rate-limited", "retry-after-ms=60000; scope=join; owner=directory");
		rememberJoinRefusal(projection, f.id, "plans", limited, null);
		assertEquals(projection.get().refusedJoins.size, 1);
		const room = store.ensureRoom(projection, f.id, "plans");
		store.switchTo(projection, room.key);
		try {
			if (way === "the row") await f.controller.leaveRoom(room.key);
			else if (way === "the card") await f.controller.endConv();
			else await f.controller.leaveDirectory(f.id);
			assertEquals(projection.get().refusedJoins.size, 0);
		} finally {
			f.close();
		}
	});
}
Deno.test("a directory that answers clears the wait it asked for once that has run out", async () => {
	for (const [ms, left] of [[1, 0], [60000, 1]]) {
		const f = fixture();
		const { projection } = f.page;
		rememberJoinRefusal(
			projection,
			f.id,
			"",
			new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=join; owner=directory`),
		);
		assertEquals(projection.get().actionRefusals.size, 1);
		await new Promise((resolve) => setTimeout(resolve, 5));
		try {
			assertEquals(await f.controller.reachDirectory("", { kind: "exact", name: "ada" }), "");
			assertEquals(projection.get().actionRefusals.size, left);
		} finally {
			f.close();
		}
	}
});
Deno.test("a join that needs a Rooms server comes back with its name and access", async () => {
	const f = fixture();
	const { projection } = f.page;
	f.page.managedSession!.actions.createRoom = () => Promise.reject(new RoomsError(NO_SERVER, ""));
	projection.set({ server: null });
	const prior = Object.getOwnPropertyDescriptor(globalThis, "location");
	Object.defineProperty(globalThis, "location", { configurable: true, value: { search: "" } });
	const typed = { room: "plans", nick: "ada", roomPreset: "private" as const };
	store.editJoin(projection, typed);
	try {
		await f.controller.join({ room: "plans", address: "", policy: privateRoomPolicy() }, {
			kind: "exact",
			name: "ada",
		});
		const resume = new URL(projection.get().serverAsk!.resume!, "https://rooms.test");
		assertEquals(Object.fromEntries(addressFields(resume)), { room: "plans", nick: "ada", private: "1" });
		assert(joinAddressHolds(resume, store.answers(projection)), "the reload brings the card back whole");
		store.editJoin(projection, { room: "other" });
		assert(!joinAddressHolds(resume, store.answers(projection)), "but not what was typed since");
		await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
		const made = new URL(projection.get().serverAsk!.resume!, "https://rooms.test");
		assertEquals([made.pathname, addressFields(made).get("room"), addressFields(made).get("private")], [
			"/join",
			"plans",
			"1",
		]);
	} finally {
		if (prior) Object.defineProperty(globalThis, "location", prior);
		else Reflect.deleteProperty(globalThis, "location");
		f.close();
	}
});
for (const kind of ["name", "link", "creation"] as const) {
	Deno.test(`a late ${kind} acquisition settles without replacing a newer directory view`, async () => {
		const f = fixture();
		const entered = deferred<void>();
		const completed = deferred<string>();
		const acquire = () => {
			entered.resolve();
			return completed.promise;
		};
		f.page.managedSession!.actions.createRoom = acquire;
		f.page.managedSession!.actions.roomLink = acquire;
		try {
			const work = kind === "creation"
				? (f.controller.openManagedRoom(f.id, "new-room", {
					visibility: "listed",
					entry: "open",
					speaking: "open",
				}),
					null)
				: f.controller.join(
					kind === "link"
						? { address: "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ", room: "Room" }
						: { address: "", room: "new-room" },
					{ kind: "exact", name: "ada" },
				);
			await entered.promise;
			store.openDir(f.page.projection, f.id, f.route);
			const directory = store.ensureDirectory(f.page.projection, f.id);
			const { showDirectory } = await import("../../web/ui/page_navigation.ts");
			showDirectory(f.page, f.id);
			completed.resolve("room");
			if (work != null) assertEquals(await work, { ok: false, code: null, text: "" });
			else await new Promise((resolve) => setTimeout(resolve, 0));
			await f.page.managedSession!.openings.close();
			assertEquals(f.page.projection.get().activeKey, directory.key);
			assertEquals(f.calls.filter(([name]) => name === "select"), []);
		} finally {
			f.close();
		}
	});
}
for (const savedPublication of ["held-publication", undefined, null]) {
	Deno.test(`managed name join with ${savedPublication === null ? "ambiguous entrances" : savedPublication == null ? "held authority" : "held publication"}`, async () => {
		const listed: RoomInfo = {
			id: "held-publication",
			name: "lobby",
			kind: "local",
			count: 1,
			origin: "",
			proof: "local",
			offers: null,
		};
		const f = fixture([listed]);
		try {
			f.current.intent.conversations.push({
				kind: "room",
				id: "held-room",
				directory: f.id,
				name: "lobby",
				publication: savedPublication ?? undefined,
				access: "saved-entry",
				control: null,
				reconnect: "requested",
				standing: null,
				draft: "",
			});
			if (savedPublication === null) {
				f.current.intent.conversations.push({ ...f.current.intent.conversations[0], id: "second-room" });
			}
			const joined = await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
			assertEquals(joined.ok, savedPublication !== null);
			if (savedPublication === null) {
				await f.controller.pickRoom(f.id, "lobby");
				assertEquals(f.page.projection.get().toasts.at(-1)?.text.includes("several saved rooms"), true);
			}
			assertEquals(
				f.calls,
				savedPublication === null
					? []
					: savedPublication == null
					? [["select", ["held-room"]]]
					: [["directoryReader", f.id], ["freeReader"], ["select", ["held-room"]]],
			);
		} finally {
			f.close();
		}
	});
}
Deno.test("managed name join does not reuse a namesake from another publication or directory", async () => {
	const f = fixture([{
		id: "current-publication",
		name: "lobby",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: "participant",
	}]);
	try {
		for (const [directory, publication] of [[f.id, "old-publication"], ["elsewhere", "current-publication"]]) {
			f.current.intent.conversations.push({
				kind: "room",
				id: directory,
				directory,
				name: "lobby",
				publication,
				access: "saved-entry",
				control: null,
				reconnect: "requested",
				standing: null,
				draft: "",
			});
		}
		assertEquals(await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" }), {
			ok: true,
		});
		assertEquals(f.calls[2], ["publicRoom", f.id, "lobby", "current-publication"]);
	} finally {
		f.close();
	}
});
Deno.test("managed name join enters the room another member opened between its read and its create", async () => {
	const listed: RoomInfo[] = [];
	const f = fixture(listed, () => {}, () => {
		listed.push({
			id: "raced-publication",
			name: "lobby",
			kind: "local",
			count: 2,
			origin: "",
			proof: "local",
			offers: "participant",
		});
		return Promise.reject(new RoomsError(ROOM_EXISTS, 'room "lobby" already exists'));
	});
	try {
		const result = await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
		assertEquals(result, { ok: true });
		assertEquals(f.calls.slice(0, 2), [["directoryReader", f.id], ["freeReader"]]);
		assertEquals(f.calls[2].slice(0, 3), ["createRoom", f.id, "lobby"]);
		assertEquals(f.calls.slice(3), [
			["directoryReader", f.id],
			["freeReader"],
			["publicRoom", f.id, "lobby", "raced-publication"],
			["select", ["room"]],
		]);
	} finally {
		f.close();
	}
});
Deno.test("managed name join refuses an invitation-only publication without creating another room", async () => {
	const f = fixture([{
		id: "invite-only",
		name: "lobby",
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: null,
	}]);
	try {
		const result = await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
		assertEquals(result.ok, false);
		assertEquals(f.calls, [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		f.close();
	}
});
Deno.test("managed name join refuses directory authority replaced during its read", async () => {
	const f = fixture([], () => {
		f.current.intent.directories[0] = { ...f.current.intent.directories[0], access: "replacement" };
	});
	try {
		const result = await f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
		assertEquals(result.ok, false);
		assertEquals(f.calls, [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		f.close();
	}
});
Deno.test("managed name join canceled during its read releases the reader without creating a room", async () => {
	const cancellation = new AbortController();
	const f = fixture([], () => cancellation.abort());
	try {
		const result = await f.controller.join(
			{ address: "", room: "lobby" },
			{ kind: "exact", name: "ada" },
			cancellation.signal,
		);
		assertEquals(result, { ok: false, code: null, text: "" }, "nothing was joined");
		assertEquals(f.calls, [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		f.close();
	}
});
Deno.test("managed moderator issuance selects the exact room through its command owner", async () => {
	const f = fixture();
	try {
		f.current.intent.conversations.push({
			kind: "room",
			id: "selected-room",
			directory: f.id,
			name: "garden",
			access: "room-access",
			source: "initiating-source",
			control: "room-manager",
			reconnect: "requested",
			standing: null,
			draft: "",
		});
		const room = store.ensureRoom(f.page.projection, f.id, "garden", { persistId: "selected-room" });
		assertEquals(await f.controller.stewardRoom(room.key), "");
		assertEquals(f.calls, [["issueRoomModerator", ["selected-room"]]]);
		assertEquals(f.current.intent.conversations[0], {
			kind: "room",
			id: "selected-room",
			directory: f.id,
			name: "garden",
			access: "room-access",
			source: "initiating-source",
			control: "room-manager",
			reconnect: "requested",
			standing: null,
			draft: "",
		});
	} finally {
		f.close();
	}
});
Deno.test("managed moderator result adopts its exact occurrence without changing room entrance", async () => {
	const f = fixture();
	const accepted = f.current;
	accepted.intent.conversations.push({
		kind: "room",
		id: "selected-room",
		directory: f.id,
		name: "garden",
		access: "room-access",
		source: "initiating-source",
		control: "room-manager",
		moderator: "room-access",
		reconnect: "requested",
		standing: null,
		draft: "",
	});
	const session = viewer({ snapshot: () => Promise.resolve(accepted) });
	let acquisitions = 0;
	const operation = {
		complete: (work: (recipe: ResultRecipe) => Promise<unknown>) => work(new ResultRecipe()),
		request: {
			originalIntent: () => ["issuance", 1, "issueRoomModerator", ["selected-room"]],
			adopted: () => Promise.resolve(false),
		},
		result: () => Promise.resolve({ moderator: "receipt-moderator" }),
		acquire: (next, mappings, releases) => {
			acquisitions++;
			const room = next.intent.conversations[0];
			assert(room.kind === "room", "The original room remains selected");
			assert(room.moderator !== "room-access", "The receipt supplies a new exact occurrence");
			assertEquals(room.access, "room-access");
			assertEquals(room.source, "initiating-source");
			assertEquals(room.control, "room-manager");
			assertEquals(mappings, [{
				result: { role: "roomAccess", key: "receipt-moderator" },
				destination: { role: "roomAccess", key: room.moderator },
			}]);
			assertEquals(releases, [], "Custody retirement preserves an entrance that aliases the old moderator");
			accepted.intent = next.intent;
			return Promise.resolve();
		},
	} as ManagedOperation;
	try {
		await completeResult(session, operation);
		assertEquals(acquisitions, 1);
	} finally {
		await session.close();
		f.close();
	}
});
for (const replaced of [false, true]) {
	Deno.test(`moderator admission conflict preserves exact manager, replaced=${replaced}`, async () => {
		const f = fixture();
		const selected = {
			kind: "room" as const,
			id: "selected",
			directory: f.id,
			name: "garden",
			source: "source",
			access: "entry",
			control: "manager",
			reconnect: "manual" as const,
			standing: null,
			draft: "",
		};
		f.current.intent.conversations.push(selected);
		const room = store.ensureRoom(f.page.projection, f.id, "garden", { persistId: selected.id });
		let attempts = 0;
		let completed = 0;
		const session = viewer({
			snapshot: () => Promise.resolve(f.current),
			prepareCommand: () =>
				Promise.resolve({
					submit: () => {
						if (++attempts === 1) {
							f.current.revision = "2";
							f.current.intent.standing = "away";
							if (replaced) selected.control = "another-manager";
							return Promise.resolve({ status: "conflict" });
						}
						return Promise.resolve({ status: "pending" });
					},
					status: () => Promise.resolve("committed"),
					free() {},
				}),
		});
		await session.readNow();
		session.completeResult = () => {
			completed++;
			return Promise.resolve();
		};
		const files = presentationFiles(f.page.projection, () => null);
		f.page.projection.set({ server: { base: "https://rooms.test/", chosen: false, directory: f.route } });
		const controller = createManagedController(
			f.page,
			{ setTheme() {}, showRoster() {}, aboutConversation() {} },
			session,
			files,
			{ refresh: () => Promise.resolve() } as unknown as ManagedHistory,
		);
		try {
			const refusal = await controller.stewardRoom(room.key);
			assertEquals(refusal === "", !replaced);
			assertEquals(completed, replaced ? 0 : 1);
			assertEquals(attempts, replaced ? 1 : 2);
		} finally {
			files.close();
			await session.close();
			f.close();
		}
	});
}

Deno.test("an invitation and a close answer with their refusal, and with nothing once they land", async () => {
	const f = fixture();
	store.openDir(f.page.projection, f.id, f.route);
	const dm = store.restoreDm(f.page.projection, f.id, "bob", "registration", "saved", true)!;
	store.switchTo(f.page.projection, dm.key);
	const session = f.page.managedSession!;
	let fail: Error | null = new RoomsError(ROOM_EXISTS, "refused");
	const land = () => fail === null ? Promise.resolve() : Promise.reject(fail);
	session.actions.run = land as typeof session.actions.run;
	session.actions.acceptInvitation = land as unknown as typeof session.actions.acceptInvitation;
	const press = () =>
		Promise.all([f.controller.acceptInvite("one"), f.controller.declineInvite("one"), f.controller.endConv()]);
	try {
		const refused = await press();
		assert(refused.every((why) => why !== ""), JSON.stringify(refused));
		assertEquals(f.page.projection.get().toasts, [], "the row that asked says it, not a toast");
		fail = new DOMException("superseded", "AbortError");
		assertEquals(await press(), ["", "", ""], "a stopped press has nothing to say");
		fail = null;
		assertEquals(await press(), ["", "", ""]);
	} finally {
		f.close();
	}
});
