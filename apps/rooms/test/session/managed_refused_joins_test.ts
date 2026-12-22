// A join its directory refused: what is kept of it, what its retry asks for, and
// what lets it go.
/// <reference lib="dom" />
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../assert.ts";
import { deferred } from "../support/managed_viewer.ts";
import { fixture } from "../support/managed_controller.ts";
import { fakeHandle } from "../support/managed_link.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import type { ManagedDrafts } from "../../web/ui/session/managed/drafts.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { NO_SERVER, RoomsError } from "../../lib/error_codes.ts";
const store = await import("../../web/ui/store.ts");
const { activeRefusal, joinRefusalKeys, rememberJoinRefusal, standingRefusedJoins } = await import(
	"../../web/ui/admission_feedback.ts"
);
const { joinRefusalTarget, roomLinkDestination, submittedRoomDestination } = await import("../../web/ui/joining.ts");
const { PageProjection } = await import("../../web/ui/store/projection.ts");
const { addressFields, joinAddress, joinAddressHolds } = await import("../../web/ui/route_address.ts");
const { privateRoomPolicy } = await import("../../web/ui/room_policy.ts");
const { RoomsProjectionProvider } = await import("../../web/ui/hooks.ts");
const { RoomsBrowserProvider } = await import("../../web/ui/controller/browser.ts");
const { RoomsSessionProvider } = await import("../../web/ui/controller/session.ts");
const { JoinRefusal } = await import("../../web/ui/sidebar/JoinRefusal.tsx");
const LINK = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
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
			assertEquals([refused.room, others.length], [kind === "private" ? "plans" : LINK, 0]);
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
Deno.test("a retry goes to the directory that refused it after home moves", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = f.page.managedSession!;
	const asked: unknown[] = [];
	session.actions.createRoom = (directory) => {
		asked.push(directory);
		return asked.length === 1
			? Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=join; owner=directory"))
			: Promise.resolve("room");
	};
	try {
		await f.controller.join({ room: "plans", address: "" }, { kind: "exact", name: "ada" });
		const [refused] = projection.get().refusedJoins.values();
		const [held] = f.current.intent.directories;
		held.home = false;
		f.current.intent.directories.push({ ...held, id: "elsewhere", access: "other-directory", home: true });
		await new Promise((resolve) => setTimeout(resolve, 5));
		await f.controller.retryJoin(refused);
		assertEquals(asked, [f.id, f.id]);
		assertEquals(projection.get().refusedJoins.size, 0);
	} finally {
		f.close();
	}
});
Deno.test("a private room refused from the sidebar is kept, held to its wait, and retried as private", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = f.page.managedSession!;
	const asked: unknown[][] = [];
	let ms = 60000;
	session.actions.createRoom = (...args) => {
		asked.push(args.slice(0, 3));
		return ms > 0
			? Promise.reject(new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=join; owner=directory`))
			: Promise.resolve("room");
	};
	const policy = privateRoomPolicy();
	try {
		await f.controller.openManagedRoom(f.id, "plans", policy);
		await f.controller.openManagedRoom(f.id, "plans", policy);
		assertEquals([asked.length, projection.get().toasts.length], [1, 0], "a wait is kept, and said on the row");
		projection.set({ actionRefusals: new Map() });
		ms = 0;
		const [refused] = projection.get().refusedJoins.values();
		await f.controller.retryJoin(refused);
		assertEquals(asked, [[f.id, "plans", policy], [f.id, "plans", policy]]);
		assertEquals(projection.get().refusedJoins.size, 0);
	} finally {
		f.close();
	}
});
Deno.test("a join given up before its refusal keeps the wait and offers no retry", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = f.page.managedSession!;
	session.actions.createRoom = () => {
		session.openings.dismiss();
		return Promise.reject(new RoomsError("rate-limited", "retry-after-ms=60000; scope=join; owner=directory"));
	};
	try {
		const joined = await f.controller.join({ room: "plans", address: "" }, { kind: "exact", name: "ada" });
		assertEquals(joined, { ok: false, code: null, text: "" });
		await session.openings.close();
		assertEquals([projection.get().refusedJoins.size, projection.get().actionRefusals.size], [0, 1]);
	} finally {
		f.close();
	}
});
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

for (const scope of ["join", "room-join"] as const) {
	Deno.test(`a refused link nobody named is said on the card and kept to retry, scope=${scope}`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
		const asked: unknown[] = [];
		f.page.managedSession!.actions.roomLink = (...args) => {
			asked.push(args.slice(0, 3));
			return asked.length === 1
				? Promise.reject(new RoomsError("rate-limited", `retry-after-ms=1; scope=${scope}; owner=directory`))
				: Promise.resolve("room");
		};
		const context = { home: null, defaultDirectory: null };
		// The room field still shows a name remembered from the join before.
		const destination = submittedRoomDestination(link, "lobby", "recent", false, "open");
		const target = joinRefusalTarget(destination, context, () => null);
		try {
			await f.controller.join(destination, { kind: "exact", name: "ada" });
			const refusals = projection.get().actionRefusals;
			assert(
				activeRefusal(refusals, joinRefusalKeys(target.directory, target.room)) != null,
				"the card finds it",
			);
			const [refused] = projection.get().refusedJoins.values();
			assertEquals([refused.directory, refused.room], [target.directory, link]);
			await new Promise((resolve) => setTimeout(resolve, 5));
			await f.controller.retryJoin(refused);
			assertEquals(asked[1], asked[0]);
			assertEquals([projection.get().refusedJoins.size, projection.get().actionRefusals.size], [0, 0]);
		} finally {
			await f.page.managedSession!.openings.close();
			f.close();
		}
	});
}
Deno.test("a retry keeps a nickname changed since the refusal", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = f.page.managedSession!;
	const names: unknown[] = [];
	const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
	session.actions.roomLink = (_directory, _uri, _name, { nick }) => {
		names.push(nick);
		return Promise.reject(new RoomsError("rate-limited", "retry-after-ms=1; scope=room-join; owner=directory"));
	};
	try {
		const at = roomLinkDestination(link, "")!.directory;
		const nickAt = (nick: string, requestedNick = nick, requestedAllocation: "exact" | "automatic" = "exact") => {
			const dirs = new Map(projection.get().dirs);
			dirs.set(at, { ...dirs.get(f.id)!, id: at, nick, requestedNick, requestedAllocation });
			projection.set({ dirs });
		};
		nickAt("ada");
		await f.controller.join({ room: "plans", address: link }, { kind: "exact", name: "bee" });
		const [first] = projection.get().refusedJoins.values();
		await settled();
		await f.controller.retryJoin(first);
		nickAt("grace");
		const [second] = projection.get().refusedJoins.values();
		await settled();
		await f.controller.retryJoin(second);
		// A name the directory assigned stays its to assign.
		nickAt("river-2", "river", "automatic");
		const [third] = projection.get().refusedJoins.values();
		await settled();
		await f.controller.retryJoin(third);
		assertEquals(names, [
			...["bee", "bee", "grace"].map((name) => ({ kind: "exact", name })),
			{ kind: "automatic", base: "river" },
		]);
	} finally {
		f.close();
	}
});
Deno.test("a Connect the reader gave up on says nothing", async () => {
	const f = fixture();
	const session = f.page.managedSession!;
	session.actions.directory = (_id, _route, _nick, _home, signal) => {
		session.openings.dismiss();
		return Promise.reject(signal!.reason);
	};
	try {
		assertEquals(await f.controller.reachDirectory("ocapn://elsewhere.iroh", { kind: "exact", name: "ada" }), "");
	} finally {
		f.close();
	}
});
Deno.test("a link typed in the room's field comes back in the address's", () => {
	const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
	const projection = new PageProjection();
	store.editJoin(projection, { room: link, nick: "ada" });
	const answers = store.answers(projection);
	const prior = Object.getOwnPropertyDescriptor(globalThis, "location");
	Object.defineProperty(globalThis, "location", { configurable: true, value: { search: "" } });
	try {
		const at = new URL(joinAddress({ address: link, nick: "ada" }), "http://rooms.example");
		assertEquals(joinAddressHolds(at, answers), true);
		assertEquals(joinAddressHolds(new URL(joinAddress({ nick: "ada" }), at), answers), false);
	} finally {
		if (prior) Object.defineProperty(globalThis, "location", prior);
		else Reflect.deleteProperty(globalThis, "location");
	}
});

const limitedJoin = (ms: number) => new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=join; owner=directory`);
/** The controller's session, able to send what the composer holds. */
function composing(f: ReturnType<typeof fixture>): ManagedRoomsSession {
	const session = f.page.managedSession!;
	session.actions.roomEnteredBy = () => Promise.resolve(null);
	return Object.assign(session, {
		pending: [],
		drafts: fakeHandle<ManagedDrafts>({
			failure: () => undefined,
			stage() {},
			sync() {},
			flush: () => Promise.resolve(),
		}),
	});
}
const settled = () => new Promise((resolve) => setTimeout(resolve, 5));
for (const command of ["/join plans", `/join ${LINK}`]) {
	Deno.test(`a wait ${command.slice(0, 11)} met holds no line of the room it was typed in, and is kept to retry`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		const clock = Object.getOwnPropertyDescriptor(performance, "now");
		let now = performance.now();
		Object.defineProperty(performance, "now", { configurable: true, value: () => now });
		let asked = 0;
		const refuse = () => {
			asked++;
			return Promise.reject(limitedJoin(60000));
		};
		Object.assign(session.actions, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
		const here = store.ensureRoom(projection, f.id, "here", { persistId: "here" });
		store.switchTo(projection, here.key);
		try {
			for (let press = 0; press < 2; press++) {
				f.controller.setDraft(command);
				f.controller.send();
				await settled();
				now += 40000;
			}
			assertEquals(asked, 1, "the wait is kept, not asked through");
			assertEquals([...projection.get().actionRefusals.keys()].filter((key) => key.startsWith("send:")), []);
			const said = store.historyOf(projection, here.key).filter((row) => row.kind === "sys").map((row) =>
				row.text
			);
			assertEquals(said.map((text) => /in (\d+)s/.exec(text)?.[1]), ["60", "20"], "each says the time left");
			assertEquals(store.activeDraft(projection).text, command, "and the command is offered again");
			assertEquals(standingRefusedJoins(projection.get()).length, 1);
			assertEquals(projection.get().toasts.length, 0);
		} finally {
			if (clock == null) Reflect.deleteProperty(performance, "now");
			else Object.defineProperty(performance, "now", clock);
			f.close();
		}
	});
	Deno.test(`a ${command.slice(0, 11)} given up for another conversation says nothing`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		const leave = () => {
			session.openings.dismiss();
			return Promise.reject(new DOMException("given up", "AbortError"));
		};
		Object.assign(session.actions, { publicRoom: leave, createRoom: leave, roomLink: leave });
		const here = store.ensureRoom(projection, f.id, "here", { persistId: "here" });
		store.switchTo(projection, here.key);
		try {
			f.controller.setDraft(command);
			f.controller.send();
			await settled();
			assertEquals(store.historyOf(projection, here.key).filter((row) => row.kind === "sys").length, 0);
			assertEquals([projection.get().toasts.length, projection.get().refusedJoins.size], [0, 0]);
		} finally {
			f.close();
		}
	});
}
Deno.test("a kept join says why it was refused last, whoever asked again", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = composing(f);
	const refusing = (error: Error) => {
		const refuse = () => Promise.reject(error);
		Object.assign(session.actions, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
	};
	const here = store.ensureRoom(projection, f.id, "here", { persistId: "here" });
	store.switchTo(projection, here.key);
	const why = () => standingRefusedJoins(projection.get()).map((join) => join.text);
	try {
		refusing(limitedJoin(1));
		f.controller.setDraft("/join plans");
		f.controller.send();
		await settled();
		const [first] = why();
		refusing(new RoomsError("no-such-room", ""));
		f.controller.setDraft("/join plans");
		f.controller.send();
		await settled();
		const [last, ...others] = why();
		assertEquals(others, []);
		assert(last !== "" && last !== first, `the reason moved on from ${JSON.stringify(first)}`);
	} finally {
		f.close();
	}
});
Deno.test("a refused link is answered by the same link, whatever name or door it is given", async () => {
	for (const way of ["card", "command"]) {
		const f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		const roomLink = session.actions.roomLink;
		session.actions.roomLink = () => Promise.reject(limitedJoin(1));
		const here = store.ensureRoom(projection, f.id, "here", { persistId: "here" });
		store.switchTo(projection, here.key);
		try {
			await f.controller.join({ room: "", address: LINK }, { kind: "exact", name: "ada" });
			assertEquals(projection.get().refusedJoins.size, 1);
			await settled();
			session.actions.roomLink = roomLink;
			if (way === "card") {
				await f.controller.join({ room: "garden", address: LINK }, { kind: "exact", name: "ada" });
			} else {
				f.controller.setDraft(`/join ${LINK}`);
				f.controller.send();
				await settled();
			}
			assertEquals(projection.get().refusedJoins.size, 0, way);
		} finally {
			f.close();
		}
	}
});
Deno.test("a refused link is not taken for a room of the same name", async () => {
	const f = fixture();
	const { projection } = f.page;
	const session = f.page.managedSession!;
	store.ensureRoom(projection, f.id, "lobby");
	session.actions.roomLink = () => Promise.reject(limitedJoin(1));
	try {
		await f.controller.join({ room: "lobby", address: LINK }, { kind: "exact", name: "ada" });
		assertEquals(standingRefusedJoins(projection.get()).length, 1, "a held room of that name does not answer it");
		await settled();
		await f.controller.join({ room: "lobby", address: "" }, { kind: "exact", name: "ada" });
		assertEquals(standingRefusedJoins(projection.get()).length, 1, "nor does joining one");
	} finally {
		f.close();
	}
});
for (const shown of [true, false]) {
	Deno.test(`a private room that could not be made is kept to retry, sidebar ${shown ? "shown" : "hidden"}`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const session = f.page.managedSession!;
		projection.set({ mobile: false, railOpen: shown });
		const createRoom = session.actions.createRoom;
		session.actions.createRoom = () => Promise.reject(new Error("the route broke"));
		const policy = privateRoomPolicy();
		try {
			await f.controller.openManagedRoom(f.id, "plans", policy);
			const [refused] = standingRefusedJoins(projection.get());
			assertEquals([refused.room, refused.asked], ["plans", { policy }]);
			assert(refused.text !== "", "with why");
			assertEquals(projection.get().toasts.map((toast) => toast.text.includes("plans")), shown ? [] : [true]);
			session.actions.createRoom = createRoom;
			await f.controller.retryJoin(refused);
			assertEquals(projection.get().refusedJoins.size, 0);
		} finally {
			f.close();
		}
	});
}
Deno.test("a refused join shows why and holds its retry through the wait", async () => {
	const f = fixture();
	const { projection } = f.page;
	projection.api.getInitialState = projection.api.getState;
	const drawn = () =>
		renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({}) },
					h(RoomsSessionProvider, { value: f.controller }, h(JoinRefusal, { onCard: null })),
				),
			),
		);
	const retry = (markup: string) => markup.match(/<button[^>]*>(?:(?!<button).)*Retry join/)?.[0] ?? "";
	try {
		f.page.managedSession!.actions.createRoom = () =>
			Promise.reject(new RoomsError("rate-limited", "retry-after-ms=60; scope=join; owner=directory"));
		await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
		const [{ text }] = projection.get().refusedJoins.values();
		const waiting = drawn();
		assert(text !== "" && waiting.includes(text) && waiting.includes("retry-countdown"), waiting);
		assert(retry(waiting).includes("disabled"), "the retry waits");
		await new Promise((resolve) => setTimeout(resolve, 80));
		const over = drawn();
		assert(over.includes(text) && !over.includes("retry-countdown"), "the reason stays once the wait is over");
		assert(retry(over) !== "" && !retry(over).includes("disabled"), "and the retry can be pressed");
	} finally {
		await f.page.managedSession!.openings.close();
		f.close();
	}
});
Deno.test("a retry spends only the answers that asked for it", () => {
	const { projection } = fixture().page;
	const asked = { room: "plans", address: "" };
	const elsewhere = { room: "plans", address: "ocapn://elsewhere.iroh", nick: "bee", roomPreset: "private" as const };
	store.editJoin(projection, elsewhere);
	store.joinSpent(projection, asked);
	const kept = store.answers(projection);
	assertEquals([kept.address.value, kept.nick.value, kept.roomPreset.value], [
		elsewhere.address,
		elsewhere.nick,
		"private",
	]);
	store.editJoin(projection, { address: "" });
	store.joinSpent(projection, asked);
	assertEquals([store.answers(projection).nick.value, store.answers(projection).roomPreset.value], ["", "open"]);
});
Deno.test("a private room refused under a held room's name says so in a notice", async () => {
	const f = fixture();
	const { projection } = f.page;
	projection.set({ mobile: false, railOpen: true });
	store.ensureRoom(projection, f.id, "plans", { persistId: "plans" });
	f.page.managedSession!.actions.createRoom = () => Promise.reject(new Error("the route broke"));
	try {
		await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
		assertEquals(standingRefusedJoins(projection.get()).length, 0);
		assertEquals(projection.get().toasts.map((toast) => toast.text.includes("plans")), [true]);
	} finally {
		f.close();
	}
});
Deno.test("a retry refused with the sidebar hidden is said in a notice", async () => {
	const f = fixture();
	const { projection } = f.page;
	projection.set({ mobile: false, railOpen: true });
	f.page.managedSession!.actions.createRoom = () => Promise.reject(new Error("the route broke"));
	f.page.managedSession!.actions.roomLink = () => Promise.reject(new Error("the route broke"));
	try {
		await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
		const asked = { destination: { room: "atlas", address: LINK }, nick: { kind: "exact" as const, name: "ada" } };
		rememberJoinRefusal(projection, roomLinkDestination(LINK, "")!.directory, LINK, limitedJoin(1), asked);
		await new Promise((resolve) => setTimeout(resolve, 5));
		assertEquals(projection.get().toasts.length, 0, "the sidebar says them while it is shown");
		projection.set({ railOpen: false });
		for (const refused of standingRefusedJoins(projection.get())) {
			assertEquals(await f.controller.retryJoin(refused), false);
		}
		const said = projection.get().toasts.map((toast) => toast.text);
		assertEquals(said.length, 2);
		assert(said.some((text) => text.includes("plans")) && said.some((text) => text.includes("atlas")), said.join());
		assertEquals(standingRefusedJoins(projection.get()).length, 2, "both are still offered");
	} finally {
		f.close();
	}
});
