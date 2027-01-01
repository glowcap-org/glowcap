// Production join gestures reuse exact directory custody and classify room
// links before invoking any directory acquisition.
/// <reference lib="dom" />
import { openedWhileTyping } from "../../../../lib/text/page.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { deferred } from "../../../support/viewer.ts";
import type { RoomInfo } from "../../../../lib/directory_publications.ts";
import { fixture } from "../../../support/session_acts.ts";
import { nameTaken } from "../../../support/attached_link.ts";
import { ROOM_EXISTS, RoomsError } from "../../../../lib/error_codes.ts";
import { OPEN_ROOM_POLICY } from "../../../../lib/room/policy.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
const { createAppActs } = await import("../../../../web/ui/app/create_app_acts.ts");
const { keepsTyped } = await import("../../../../web/ui/app/places.ts");
const state = await import("../../../../web/ui/state/all.ts");
for (const line of ["introducing", "live", "closed"] as const) {
	Deno.test(`direct rail close removes the same conversation as confirmed Close, line=${line}`, async () => {
		const f = fixture();
		state.openDir(f.tab.store, f.id, f.route);
		const dm = {
			...state.restoreDm(f.tab.store, f.id, "guest-2", "peer-registration", "saved", false)!,
			line: { state: line },
		};
		state.put(f.tab.store, dm);
		try {
			// The rail targets its own row even while another conversation is open.
			state.switchTo(f.tab.store, state.ensureDirectory(f.tab.store, f.id).key);
			await f.acts.leaveConversation(dm.key);
			assertEquals(f.calls, [["leaveConversation", ["saved"]]]);
			state.switchTo(f.tab.store, dm.key);
			await f.acts.leaveConversation(dm.key);
			assertEquals(f.calls[1], f.calls[0]);
		} finally {
			f.close();
		}
	});
}
for (const meanwhile of ["stayed", "went elsewhere", "opened another", "stopped", "closed it", "page closed"]) {
	Deno.test(`a direct reconnect keeps the person's identity and ends only when stopped: ${meanwhile}`, async () => {
		const f = fixture();
		state.openDir(f.tab.store, f.id, f.route);
		const dm = state.restoreDm(f.tab.store, f.id, "bob", "original-registration", "saved", true)!;
		const entered = deferred<void>();
		const registered = deferred<void>();
		const session = f.tab.session!;
		session.directoryRegistered = () => {
			entered.resolve();
			return registered.promise;
		};
		let landed = false;
		session.requests.direct = (...args) => {
			assertEquals(args.slice(0, 3), [f.id, "bob", "original-registration"]);
			landed = true;
			return Promise.resolve("saved");
		};
		try {
			state.switchTo(f.tab.store, dm.key);
			const reconnect = f.acts.recoverDm(dm.key);
			await entered.promise;
			const ended = ["stopped", "closed it", "page closed"].includes(meanwhile);
			if (meanwhile === "stopped") f.acts.stopReconnect(dm.key);
			else if (meanwhile === "closed it") await f.acts.leaveConversation(dm.key);
			else if (meanwhile === "page closed") session.openings.stop();
			else if (meanwhile !== "stayed") {
				if (meanwhile === "went elsewhere") session.openings.dismiss();
				else await session.openings.run(() => Promise.resolve());
				state.switchTo(f.tab.store, state.ensureDirectory(f.tab.store, f.id).key);
			}
			registered.resolve();
			assertEquals(await reconnect, "");
			assertEquals(
				f.calls.filter(([name]) => name === "select"),
				meanwhile === "stayed" ? [["select", ["saved"]]] : [],
			);
			await session.openings.close();
			assertEquals(landed, !ended);
			assertEquals(session.openings.underWay.size, 0);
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
	state.openDir(f.tab.store, f.id, f.route);
	const session = f.tab.session!;
	const asked = deferred<void>();
	const registered = deferred<void>();
	session.directoryRegistered = (original) => {
		assertEquals(original.id, f.id);
		asked.resolve();
		return registered.promise;
	};
	try {
		const pick = f.acts.pickRoom(f.id, "new-room");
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
Deno.test("a held conversation shows even when the session will not keep the choice", async () => {
	const f = fixture();
	const { store, session } = f.tab;
	state.openDir(store, f.id, "127.0.0.1:1234");
	const room = state.ensureRoom(store, f.id, "lobby", { persistId: "lobby", policy: OPEN_ROOM_POLICY });
	const other = state.ensureRoom(store, f.id, "porch", { persistId: "porch", policy: OPEN_ROOM_POLICY });
	session!.navigation.select = () => Promise.reject(new LocalRefusal("not-directory"));
	try {
		assertEquals(await f.acts.pickRoom(f.id, "lobby", room.key), true);
		assertEquals(await f.acts.showConv(other.key), true);
		assertEquals(store.get().activeKey, other.key);
		assertEquals(store.get().toasts.length > 0, true, "and the refusal is said");
	} finally {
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
	const openings = f.tab.session!.openings;
	const release = deferred<void>();
	const selected: boolean[] = [];
	const pending = openings.run(async (attempt) => {
		await release.promise;
		selected.push(!attempt.signal.aborted);
	});
	try {
		const app = createAppActs(
			f.tab,
			(path) => {
				navigated.push(path);
				// A fresh arrival at the directory supersedes acquisition.
				openings.dismiss();
			},
			() => active,
			() => Promise.reject(new Error("unexpected workspace open")),
		);
		await app.showActiveConversation(Promise.resolve());
		assertEquals(navigated, []);
		release.resolve();
		await pending;
		assertEquals(selected, [true]);
		active = "/directory#dir=other";
		await app.showActiveConversation(Promise.resolve(false));
		assertEquals(navigated, [], "nothing opened, so the page stays");
		await app.showActiveConversation(Promise.resolve(true));
		assertEquals(navigated, [active]);
		// Words typed on the page while it opens keep the page.
		const opened = deferred<void>();
		const showing = app.showActiveConversation(opened.promise);
		f.tab.unsavedForms.mark(Symbol("reason"), true, null, true);
		opened.resolve();
		await showing;
		assertEquals(navigated, [active]);
		assertEquals(f.tab.store.get().toasts.map(({ text }) => text), [openedWhileTyping]);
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
		const session = f.tab.session!;
		session.requests.direct = () => Promise.resolve("direct");
		session.navigation.select = () => {
			entered.resolve();
			return release.promise;
		};
		const selecting = verb === "startDm"
			? f.acts.startDm("bo")
			: verb === "pickRoom"
			? f.acts.pickRoom(f.id, "created")
			: f.acts.openManagedRoom(f.id, "created", { entry: "open", visibility: "listed", speaking: "open" });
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
		const app = createAppActs(
			f.tab,
			(path) => navigated.push(path),
			() => active,
			() => Promise.reject(new Error("unexpected workspace open")),
		);
		const showing = app.showActiveConversation(release.promise);
		try {
			assertEquals(navigated, []);
			if (superseded === "conversation") {
				active = "/room/newer";
				await app.showActiveConversation(Promise.resolve());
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
		assertEquals(await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" }), {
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
		f.acts.pickRoom(f.id, "new-room");
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(f.calls.slice(0, 2), [["directoryReader", f.id], ["freeReader"]]);
		assertEquals(f.calls[2].slice(0, 3), ["createRoom", f.id, "new-room"]);
		assertEquals(f.calls[3], ["select", ["room"]]);
		assertEquals(f.readsOutside(), 0, "the listing is read inside the link's request");
	} finally {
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
		f.tab.session!.requests.createRoom = acquire;
		f.tab.session!.requests.roomLink = acquire;
		try {
			const work = kind === "creation"
				? (f.acts.openManagedRoom(f.id, "new-room", {
					visibility: "listed",
					entry: "open",
					speaking: "open",
				}),
					null)
				: f.acts.join(
					kind === "link"
						? { address: "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ", room: "Room" }
						: { address: "", room: "new-room" },
					{ kind: "exact", name: "ada" },
				);
			await entered.promise;
			state.openDir(f.tab.store, f.id, f.route);
			const directory = state.ensureDirectory(f.tab.store, f.id);
			const { showDirectory } = await import("../../../../web/ui/app/places.ts");
			showDirectory(f.tab, f.id);
			completed.resolve("room");
			if (work != null) assertEquals(await work, { ok: false, code: null, text: "" });
			else await new Promise((resolve) => setTimeout(resolve, 0));
			await f.tab.session!.openings.close();
			assertEquals(f.tab.store.get().activeKey, directory.key);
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
			const joined = await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
			assertEquals(joined.ok, savedPublication !== null);
			if (savedPublication === null) {
				await f.acts.pickRoom(f.id, "lobby");
				assertEquals(f.tab.store.get().toasts.at(-1)?.text.includes("several saved rooms"), true);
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
		assertEquals(await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" }), {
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
		return Promise.reject(nameTaken("lobby"));
	});
	try {
		const result = await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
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
		const result = await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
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
		const result = await f.acts.join({ address: "", room: "lobby" }, { kind: "exact", name: "ada" });
		assertEquals(result.ok, false);
		assertEquals(f.calls, [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		f.close();
	}
});
Deno.test("a join that offers its directory as home makes it home", async () => {
	const f = fixture();
	f.workspace.directoryRouteHeld = () => Promise.resolve(false);
	const nick = { kind: "exact", name: "ada" } as const;
	try {
		await f.acts.join({ address: f.route, room: "lobby" }, nick, { home: true });
		assertEquals(f.calls[0], ["directory", f.id, f.route, nick, true]);
	} finally {
		f.close();
	}
});
Deno.test("managed name join canceled during its read releases the reader without creating a room", async () => {
	const cancellation = new AbortController();
	const f = fixture([], () => cancellation.abort());
	try {
		const result = await f.acts.join(
			{ address: "", room: "lobby" },
			{ kind: "exact", name: "ada" },
			{ signal: cancellation.signal },
		);
		assertEquals(result, { ok: false, code: null, text: "" }, "nothing was joined");
		assertEquals(f.calls, [["directoryReader", f.id], ["freeReader"]]);
	} finally {
		f.close();
	}
});
Deno.test("only words written since a press to the conversation on screen are newer than it", () => {
	const f = fixture();
	const { store } = f.tab;
	try {
		state.openDir(store, f.id, f.route);
		const open = state.ensureRoom(store, f.id, "open", { persistId: "open" });
		const other = state.ensureRoom(store, f.id, "other", { persistId: "other" });
		state.switchTo(store, open.key);
		state.setDraft(store, "before", open.key);
		let kept = 0;
		const newer = keepsTyped(f.tab, () => kept++);
		assertEquals(newer(), false, "written before the press");
		state.setDraft(store, "elsewhere", other.key);
		assertEquals(newer(), false, "written to another conversation");
		state.setDraft(store, "", open.key);
		assertEquals(newer(), false, "cleared by a send");
		assertEquals([kept, store.get().toasts.length], [0, 0]);
		state.setDraft(store, "since", open.key);
		assertEquals(newer(), true);
		assertEquals(kept, 1);
		assertEquals(store.get().toasts.map(({ text }) => text), [openedWhileTyping]);
		state.switchTo(store, other.key);
		assertEquals(newer(), true, "written to the conversation the reader moved to");
		state.setDraft(store, "", other.key);
		assertEquals(newer(), false, "the reader moved on themselves");
	} finally {
		f.close();
	}
});

Deno.test("an invitation and a close answer with their refusal, and with nothing once they land", async () => {
	const f = fixture();
	state.openDir(f.tab.store, f.id, f.route);
	const dm = state.restoreDm(f.tab.store, f.id, "bob", "registration", "saved", true)!;
	state.switchTo(f.tab.store, dm.key);
	const session = f.tab.session!;
	let fail: Error | null = new RoomsError(ROOM_EXISTS, "refused");
	const land = () => fail === null ? Promise.resolve() : Promise.reject(fail);
	session.requests.run = land as typeof session.requests.run;
	session.requests.acceptInvitation = land as unknown as typeof session.requests.acceptInvitation;
	const press = () =>
		Promise.all([f.acts.acceptInvite("one"), f.acts.declineInvite("one"), f.acts.leaveConversation(dm.key)]);
	try {
		const refused = await press();
		assert(refused.every((why) => why !== ""), JSON.stringify(refused));
		assertEquals(f.tab.store.get().toasts, [], "the row that asked says it, not a toast");
		fail = new DOMException("superseded", "AbortError");
		assertEquals(await press(), ["", "", ""], "a stopped press has nothing to say");
		fail = null;
		assertEquals(await press(), ["", "", ""]);
	} finally {
		f.close();
	}
});
