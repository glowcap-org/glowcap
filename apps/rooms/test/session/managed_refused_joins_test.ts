// A join its directory refused: what is kept of it, what its retry asks for, and
// what lets it go.
/// <reference lib="dom" />
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../assert.ts";
import { deferred, heldRoom } from "../support/managed_viewer.ts";
import { fixture } from "../support/managed_controller.ts";
import { replacing } from "../support/page_globals.ts";
import { fakeHandle } from "../support/managed_link.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import type { ManagedDrafts } from "../../web/ui/session/managed/lines/drafts.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { NO_SERVER, RoomsError } from "../../lib/error_codes.ts";
import { retryCountdown } from "../../lib/text/admission.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
const store = await import("../../web/ui/store.ts");
const { activeRefusal, joinRefusalKeys, rememberJoinRefusal, standingRefusedJoins } = await import(
	"../../web/ui/rooms/admission_feedback.ts"
);
const { directoryDestinationContext, joinRefusalTarget, roomLinkDestination, submittedRoomDestination } = await import(
	"../../web/ui/rooms/joining.ts"
);
const { PageProjection } = await import("../../web/ui/store/projection.ts");
const { addressFields, joinAddress, joinAddressHolds } = await import("../../web/ui/rooms/route_address.ts");
const { privateRoomPolicy } = await import("../../web/ui/rooms/room_policy.ts");
const { RoomsProjectionProvider } = await import("../../web/ui/hooks.ts");
const { RoomRow } = await import("../../web/ui/sidebar/rows.tsx");
const { membershipStatus } = await import("../../web/ui/session/managed/rooms/membership_status.ts");
const { RoomsBrowserProvider } = await import("../../web/ui/controller/browser.ts");
const { RoomsSessionProvider } = await import("../../web/ui/controller/session.ts");
const { JoinRefusal } = await import("../../web/ui/sidebar/JoinRefusal.tsx");
const LINK = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
const ADA = { kind: "exact", name: "ada" } as const;
const limited = (ms: number, scope = "join") =>
	new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=${scope}; owner=directory`);
/** Long enough for a wait of a millisecond to run out. */
const settled = () => new Promise((resolve) => setTimeout(resolve, 5));
for (const kind of ["private", "link"] as const) {
	Deno.test(`retrying a refused ${kind} join asks for exactly that join again`, async () => {
		await using f = fixture();
		const asked: unknown[][] = [];
		const acquire = (...args: unknown[]) => {
			asked.push(args.slice(0, 4));
			return asked.length === 1 ? Promise.reject(limited(1)) : Promise.resolve("room");
		};
		f.session.actions.createRoom = acquire;
		f.session.actions.roomLink = acquire;
		const joined = await f.controller.join(
			kind === "private"
				? { room: "plans", address: "", policy: privateRoomPolicy() }
				: { room: "plans", address: LINK },
			ADA,
		);
		assertEquals(joined.ok, false);
		const [refused, ...others] = f.page.projection.get().refusedJoins.values();
		assertEquals([refused.room, others.length], [kind === "private" ? "plans" : LINK, 0]);
		await settled();
		await f.controller.retryJoin(refused);
		assertEquals(asked.length, 2);
		assertEquals(asked[1].slice(0, 3), asked[0].slice(0, 3));
		assertEquals(f.page.projection.get().actionRefusals.size, 0);
		assertEquals(f.page.projection.get().refusedJoins.size, 0);
	});
}
for (const ending of ["superseded", "broken"] as const) {
	Deno.test(`a ${ending} retry keeps the refused join and what the card holds`, async () => {
		await using f = fixture();
		const { projection } = f.page;
		const entered = deferred<void>();
		let tries = 0;
		f.session.actions.createRoom = (...args: unknown[]) => {
			tries += 1;
			if (tries === 1) {
				return Promise.reject(limited(1));
			}
			entered.resolve();
			if (ending === "broken") return Promise.reject(new Error("the route broke"));
			const { signal } = args[3] as { signal: AbortSignal };
			return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
		};
		const answers = { room: "plans", nick: "ada", roomPreset: "private" as const };
		const kept = () => [...projection.get().refusedJoins.values()][0];
		store.editJoin(projection, answers);
		await f.controller.join(
			{ room: "plans", address: "", policy: privateRoomPolicy() },
			ADA,
		);
		const refused = kept();
		await settled();
		const retry = f.controller.retryJoin(refused);
		await entered.promise;
		if (ending === "superseded") f.session.openings.dismiss();
		await retry;
		assertEquals(kept().asked, refused.asked, "it can be asked for again");
		assertEquals(kept().text === refused.text, ending === "superseded", "and says what broke it last");
		const { room, nick, roomPreset } = store.answers(projection);
		assertEquals([room.value, nick.value, roomPreset.value], ["plans", "ada", "private"]);
		assertEquals(projection.get().toasts.length, 0);
	});
}
for (const stage of ["registration", "listing", "snapshot"] as const) {
	Deno.test(`a retry given up during the ${stage} keeps the refused join`, async () => {
		using f = fixture();
		const { projection } = f.page;
		const session = f.session;
		session.actions.createRoom = () => Promise.reject(limited(1));
		await f.controller.join(
			{ room: "plans", address: "", policy: privateRoomPolicy() },
			ADA,
		);
		const [refused] = projection.get().refusedJoins.values();
		await settled();
		let gaveUp = 0;
		const giveUp = () => {
			gaveUp += 1;
			session.openings.dismiss();
		};
		session.actions.createRoom = () => Promise.reject(new Error("a room was made after the retry was given up"));
		if (stage === "registration") {
			// Reaching the directory waits for it first, then entering the room.
			let waits = 0;
			session.directoryRegistered = () => Promise.resolve(++waits === 2 ? giveUp() : undefined);
		} else if (stage === "listing") {
			const request = session.request;
			session.request = ((call, ...rest) => (giveUp(), request.call(session, call, ...rest))) as typeof request;
		} else {
			session.readBeforeSending = () => (giveUp(), Promise.resolve(f.current));
		}
		await f.controller.retryJoin(refused);
		await session.openings.close();
		assert(gaveUp > 0, "the retry never reached the stage");
		assertEquals([...projection.get().refusedJoins.values()], [refused]);
		assertEquals(projection.get().toasts.length, 0);
	});
}
Deno.test("a retry goes to the directory that refused it after home moves", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = f.session;
	const asked: unknown[] = [];
	session.actions.createRoom = (directory) => {
		asked.push(directory);
		return asked.length === 1 ? Promise.reject(limited(1)) : Promise.resolve("room");
	};
	await f.controller.join({ room: "plans", address: "" }, ADA);
	const [refused] = projection.get().refusedJoins.values();
	const [held] = f.current.intent.directories;
	held.home = false;
	f.current.intent.directories.push({ ...held, id: "elsewhere", access: "other-directory", home: true });
	await settled();
	await f.controller.retryJoin(refused);
	assertEquals(asked, [f.id, f.id]);
	assertEquals(projection.get().refusedJoins.size, 0);
});
Deno.test("a private room refused from the sidebar is kept, held to its wait, and retried as private", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = f.session;
	const asked: unknown[][] = [];
	let ms = 60000;
	session.actions.createRoom = (...args) => {
		asked.push(args.slice(0, 3));
		return ms > 0 ? Promise.reject(limited(ms)) : Promise.resolve("room");
	};
	const policy = privateRoomPolicy();
	await f.controller.openManagedRoom(f.id, "plans", policy);
	await f.controller.openManagedRoom(f.id, "plans", policy);
	assertEquals([asked.length, projection.get().toasts.length], [1, 0], "a wait is kept, and said on the row");
	projection.set({ actionRefusals: new Map() });
	ms = 0;
	const [refused] = projection.get().refusedJoins.values();
	await f.controller.retryJoin(refused);
	assertEquals(asked, [[f.id, "plans", policy], [f.id, "plans", policy]]);
	assertEquals(projection.get().refusedJoins.size, 0);
});
Deno.test("a join given up before its refusal keeps the wait and offers no retry", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = f.session;
	session.actions.createRoom = () => {
		session.openings.dismiss();
		return Promise.reject(limited(60000));
	};
	const joined = await f.controller.join({ room: "plans", address: "" }, ADA);
	assertEquals(joined, { ok: false, code: null, text: "" });
	await session.openings.close();
	assertEquals([projection.get().refusedJoins.size, projection.get().actionRefusals.size], [0, 1]);
});
Deno.test("a directory that answers clears the wait it asked for once that has run out", async () => {
	for (const [ms, left] of [[1, 0], [60000, 1]]) {
		using f = fixture();
		const { projection } = f.page;
		rememberJoinRefusal(
			projection,
			f.id,
			"",
			limited(ms),
		);
		assertEquals(projection.get().actionRefusals.size, 1);
		await settled();
		assertEquals(await f.controller.reachDirectory("", ADA), "");
		assertEquals(projection.get().actionRefusals.size, left);
	}
});
Deno.test("a join that needs a Rooms server comes back with its name and access", async () => {
	using f = fixture();
	const { projection } = f.page;
	f.session.actions.createRoom = () => Promise.reject(new RoomsError(NO_SERVER, ""));
	projection.set({ server: null });
	using _location = replacing(globalThis, "location", { search: "" });
	const typed = { room: "plans", nick: "ada", roomPreset: "private" as const };
	store.editJoin(projection, typed);
	await f.controller.join({ room: "plans", address: "", policy: privateRoomPolicy() }, ADA);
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
});

for (const scope of ["join", "room-join"] as const) {
	Deno.test(`a refused link nobody named is said on the card and kept to retry, scope=${scope}`, async () => {
		await using f = fixture();
		const { projection } = f.page;
		const asked: unknown[] = [];
		f.session.actions.roomLink = (...args) => {
			asked.push(args.slice(0, 3));
			return asked.length === 1 ? Promise.reject(limited(1, scope)) : Promise.resolve("room");
		};
		const context = directoryDestinationContext(null, null, () => null);
		// The room field still shows a name remembered from the join before.
		const destination = submittedRoomDestination(LINK, "lobby", "recent", false, "open");
		const target = joinRefusalTarget(destination, context, () => null);
		await f.controller.join(destination, ADA);
		const refusals = projection.get().actionRefusals;
		assert(
			activeRefusal(refusals, joinRefusalKeys(target.directory, target.room)) != null,
			"the card finds it",
		);
		const [refused] = projection.get().refusedJoins.values();
		assertEquals([refused.directory, refused.room], [target.directory, LINK]);
		await settled();
		await f.controller.retryJoin(refused);
		assertEquals(asked[1], asked[0]);
		assertEquals([projection.get().refusedJoins.size, projection.get().actionRefusals.size], [0, 0]);
	});
}
Deno.test("a retry keeps a nickname changed since the refusal", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = f.session;
	const names: unknown[] = [];
	session.actions.roomLink = (_directory, _uri, _name, { nick }) => {
		names.push(nick);
		return Promise.reject(limited(1, "room-join"));
	};
	const at = roomLinkDestination(LINK, "")!.directory;
	const nickAt = (nick: string, requestedNick = nick, requestedAllocation: "exact" | "automatic" = "exact") => {
		const dirs = new Map(projection.get().dirs);
		dirs.set(at, { ...dirs.get(f.id)!, id: at, nick, requestedNick, requestedAllocation });
		projection.set({ dirs });
	};
	nickAt("ada");
	await f.controller.join({ room: "plans", address: LINK }, { kind: "exact", name: "bee" });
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
});
Deno.test("a Connect the reader gave up on says nothing", async () => {
	using f = fixture();
	const session = f.session;
	session.actions.directory = (_id, _route, _nick, _home, signal) => {
		session.openings.dismiss();
		return Promise.reject(signal!.reason);
	};
	assertEquals(await f.controller.reachDirectory("ocapn://elsewhere.iroh", ADA), "");
});
Deno.test("a link typed in the room's field comes back in the address's", () => {
	const projection = new PageProjection();
	store.editJoin(projection, { room: LINK, nick: "ada" });
	const answers = store.answers(projection);
	using _location = replacing(globalThis, "location", { search: "" });
	const at = new URL(joinAddress({ address: LINK, nick: "ada" }), "http://rooms.example");
	assertEquals(joinAddressHolds(at, answers), true);
	assertEquals(joinAddressHolds(new URL(joinAddress({ nick: "ada" }), at), answers), false);
});

/** The controller's session in an open room, able to send what the composer holds. */
function composing(f: ReturnType<typeof fixture>): ManagedRoomsSession {
	const { session, page: { projection } } = f;
	const here = store.ensureRoom(projection, f.id, "here", { persistId: "here" });
	store.switchTo(projection, here.key);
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
async function sends(f: ReturnType<typeof fixture>, line: string): Promise<void> {
	f.controller.setDraft(line);
	f.controller.send();
	await settled();
}
for (const command of ["/join plans", `/join ${LINK}`]) {
	Deno.test(`a wait ${command.slice(0, 11)} met holds no line of the room it was typed in, and is kept to retry`, async () => {
		using f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		let now = performance.now();
		using _clock = replacing(performance, "now", () => now);
		let asked = 0;
		const refuse = () => {
			asked++;
			return Promise.reject(limited(60000));
		};
		Object.assign(session.actions, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
		for (let press = 0; press < 2; press++) {
			await sends(f, command);
			now += 40000;
		}
		assertEquals(asked, 1, "the wait is kept, not asked through");
		assertEquals([...projection.get().actionRefusals.keys()].filter((key) => key.startsWith("send:")), []);
		const said = store.historyOf(projection, projection.get().activeKey!).filter((row) => row.kind === "sys").map((
			row,
		) => row.text);
		assertEquals(said.map((text) => /in (\d+)s/.exec(text)?.[1]), ["60", "20"], "each says the time left");
		assertEquals(store.draftFor(projection).text, command, "and the command is offered again");
		assertEquals(standingRefusedJoins(projection.get()).length, 1);
		assertEquals(projection.get().toasts.length, 0);
	});
	Deno.test(`a ${command.slice(0, 11)} given up for another conversation says nothing`, async () => {
		using f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		const leave = () => {
			session.openings.dismiss();
			return Promise.reject(new DOMException("given up", "AbortError"));
		};
		Object.assign(session.actions, { publicRoom: leave, createRoom: leave, roomLink: leave });
		await sends(f, command);
		assertEquals(
			store.historyOf(projection, projection.get().activeKey!).filter((row) => row.kind === "sys").length,
			0,
		);
		assertEquals([projection.get().toasts.length, projection.get().refusedJoins.size], [0, 0]);
	});
}
Deno.test("a kept join says why it was refused last, whoever asked again", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = composing(f);
	const refusing = (error: Error) => {
		const refuse = () => Promise.reject(error);
		Object.assign(session.actions, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
	};
	const why = () => standingRefusedJoins(projection.get()).map((join) => join.text);
	refusing(limited(1));
	await sends(f, "/join plans");
	const [first] = why();
	refusing(new RoomsError("no-such-room", ""));
	await sends(f, "/join plans");
	const [last, ...others] = why();
	assertEquals(others, []);
	assert(last !== "" && last !== first, `the reason moved on from ${JSON.stringify(first)}`);
});
Deno.test("a retry asks for the room as it was asked for last", async () => {
	for (const [first, second] of [["the card", "room"], ["the sidebar", "room"], ["the card", "directory"]]) {
		using f = fixture();
		const { projection } = f.page;
		const created: string[] = [];
		let refusal: Error = limited(1);
		f.session.actions.createRoom = (_directory, _room, policy) => {
			created.push(policy.visibility);
			return Promise.reject(refusal);
		};
		const open = { room: "plans", address: "", policy: OPEN_ROOM_POLICY };
		if (first === "the card") await f.controller.join(open, ADA);
		else await f.controller.openManagedRoom(f.id, "plans", OPEN_ROOM_POLICY);
		await settled();
		refusal = new Error("the route broke");
		const { run } = f.session.actions;
		// A nickname changed on the way is asked of the directory first.
		if (second === "directory") f.session.actions.run = () => Promise.reject(refusal);
		const nick = { kind: "exact", name: second === "directory" ? "bee" : "ada" } as const;
		await f.controller.join({ ...open, policy: privateRoomPolicy() }, nick);
		f.session.actions.run = run;
		const [kept, ...others] = standingRefusedJoins(projection.get());
		assertEquals(others, []);
		await f.controller.retryJoin(kept);
		const asked = second === "room" ? ["secret", "secret"] : ["secret"];
		assertEquals(created, [OPEN_ROOM_POLICY.visibility, ...asked], `${first}, then refused by the ${second}`);
	}
});
Deno.test("a name typed with a space around it is one refused join, answered when it lands", async () => {
	using f = fixture();
	const { projection } = f.page;
	const createRoom = f.session.actions.createRoom;
	f.session.actions.createRoom = () => Promise.reject(limited(1));
	const asked = { room: "plans ", address: "", policy: privateRoomPolicy() };
	await f.controller.join(asked, ADA);
	assertEquals(standingRefusedJoins(projection.get()).map((join) => join.room), ["plans "]);
	await settled();
	f.session.actions.createRoom = createRoom;
	await f.controller.join(asked, ADA);
	assertEquals(projection.get().refusedJoins.size, 0);
});
Deno.test("a room asked for as private and then as open is retried as open", async () => {
	using f = fixture();
	const { projection } = f.page;
	const created: string[] = [];
	f.session.actions.createRoom = (_directory, _room, policy) => {
		created.push(policy.visibility);
		return Promise.reject(new Error("the route broke"));
	};
	await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
	await f.controller.pickRoom(f.id, "plans");
	const [kept, ...others] = standingRefusedJoins(projection.get());
	assertEquals(others, []);
	await f.controller.retryJoin(kept);
	assertEquals(created, ["secret", OPEN_ROOM_POLICY.visibility, OPEN_ROOM_POLICY.visibility]);
});
Deno.test("a refused link is answered by the same link, whatever name or door it is given", async () => {
	for (const way of ["card", "command"]) {
		using f = fixture();
		const { projection } = f.page;
		const session = composing(f);
		const roomLink = session.actions.roomLink;
		session.actions.roomLink = () => Promise.reject(limited(1));
		await f.controller.join({ room: "", address: LINK }, ADA);
		assertEquals(projection.get().refusedJoins.size, 1);
		await settled();
		session.actions.roomLink = roomLink;
		if (way === "card") {
			await f.controller.join({ room: "garden", address: LINK }, ADA);
		} else {
			await sends(f, `/join ${LINK}`);
		}
		assertEquals(projection.get().refusedJoins.size, 0, way);
	}
});
Deno.test("a refused link is not taken for a room of the same name", async () => {
	using f = fixture();
	const { projection } = f.page;
	const session = f.session;
	store.ensureRoom(projection, f.id, "lobby", { persistId: "lobby" });
	session.actions.roomLink = () => Promise.reject(limited(1));
	await f.controller.join({ room: "lobby", address: LINK }, ADA);
	assertEquals(standingRefusedJoins(projection.get()).length, 1, "a held room of that name does not answer it");
	await settled();
	await f.controller.join({ room: "lobby", address: "" }, ADA);
	assertEquals(standingRefusedJoins(projection.get()).length, 1, "nor does joining one");
});
for (const shown of [true, false]) {
	Deno.test(`a private room that could not be made is kept to retry, sidebar ${shown ? "shown" : "hidden"}`, async () => {
		using f = fixture();
		const { projection } = f.page;
		const session = f.session;
		projection.set({ mobile: false, railOpen: shown });
		const createRoom = session.actions.createRoom;
		session.actions.createRoom = () => Promise.reject(new Error("the route broke"));
		const policy = privateRoomPolicy();
		await f.controller.openManagedRoom(f.id, "plans", policy);
		const [refused] = standingRefusedJoins(projection.get());
		assertEquals([refused.room, refused.asked], ["plans", { policy }]);
		assert(refused.text !== "", "with why");
		assertEquals(projection.get().toasts.map((toast) => toast.text.includes("plans")), shown ? [] : [true]);
		session.actions.createRoom = createRoom;
		await f.controller.retryJoin(refused);
		assertEquals(projection.get().refusedJoins.size, 0);
	});
}
Deno.test("a refused join shows why and holds its retry through the wait", async () => {
	await using f = fixture();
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
	f.session.actions.createRoom = () => Promise.reject(limited(60));
	await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
	const [{ text }] = projection.get().refusedJoins.values();
	const waiting = drawn();
	assert(text !== "" && waiting.includes(text) && waiting.includes("retry-countdown"), waiting);
	assert(retry(waiting).includes("disabled"), "the retry waits");
	await new Promise((resolve) => setTimeout(resolve, 80));
	const over = drawn();
	assert(over.includes(text) && !over.includes("retry-countdown"), "the reason stays once the wait is over");
	assert(retry(over) !== "" && !retry(over).includes("disabled"), "and the retry can be pressed");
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
	using f = fixture();
	const { projection } = f.page;
	projection.set({ mobile: false, railOpen: true });
	store.ensureRoom(projection, f.id, "plans", { persistId: "plans" });
	f.session.actions.createRoom = () => Promise.reject(new Error("the route broke"));
	await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
	assertEquals(standingRefusedJoins(projection.get()).length, 0);
	assertEquals(projection.get().toasts.map((toast) => toast.text.includes("plans")), [true]);
});
Deno.test("a retry refused with the sidebar hidden is said in a notice", async () => {
	using f = fixture();
	const { projection } = f.page;
	projection.set({ mobile: false, railOpen: true });
	f.session.actions.createRoom = () => Promise.reject(new Error("the route broke"));
	f.session.actions.roomLink = () => Promise.reject(new Error("the route broke"));
	await f.controller.openManagedRoom(f.id, "plans", privateRoomPolicy());
	const asked = { destination: { room: "atlas", address: LINK }, nick: { kind: "exact" as const, name: "ada" } };
	rememberJoinRefusal(projection, roomLinkDestination(LINK, "")!.directory, LINK, limited(1), asked);
	await settled();
	assertEquals(projection.get().toasts.length, 0, "the sidebar says them while it is shown");
	projection.set({ railOpen: false });
	for (const refused of standingRefusedJoins(projection.get())) {
		assertEquals(await f.controller.retryJoin(refused), false);
	}
	const said = projection.get().toasts.map((toast) => toast.text);
	assertEquals(said.length, 2);
	assert(said.some((text) => text.includes("plans")) && said.some((text) => text.includes("atlas")), said.join());
	assertEquals(standingRefusedJoins(projection.get()).length, 2, "both are still offered");
});

Deno.test("a directory's wait is said on each room it holds", async () => {
	await using f = fixture();
	const { projection } = f.page;
	const [first, second] = ["one", "two"].map((name) => {
		f.session.current?.intent.conversations.push(heldRoom({ id: name, name, directory: f.id }));
		return store.ensureRoom(projection, f.id, name, { persistId: name });
	});
	const said = () => activeRefusal(projection.get().actionRefusals, joinRefusalKeys(f.id, "two"))?.target?.room;
	rememberJoinRefusal(projection, f.id, first.id, limited(60_000));
	assertEquals(said(), "one");
	await f.controller.pickRoom(f.id, second.id, second.key);
	assertEquals(said(), "two", "opening it says why it is not joined");
	assertEquals(projection.get().refusedJoins.size, 0, "a held room is no join to retry");
});

Deno.test("a room that joined says nothing of its directory's wait, which goes once the join it met is over", async () => {
	await using f = fixture();
	const { projection } = f.page;
	const [, second] = ["one", "two"].map((name) => {
		f.session.current?.intent.conversations.push(heldRoom({ id: name, name, directory: f.id }));
		return store.ensureRoom(projection, f.id, name, { persistId: name });
	});
	const update = membershipStatus(projection, () => {});
	const failure = limited(60_000);
	const { message: reason, code, detail } = failure;
	const told = { status: -12, reason, code, detail, retryAfterMs: 60_000, scope: "join", owner: "directory" };
	update({ failures: [{ target: { kind: "room", id: "one" }, reason, failure: told }] });
	await f.controller.pickRoom(f.id, second.id, second.key);
	projection.api.getInitialState = projection.api.getState;
	const row = () => {
		const conv = store.getConv(projection, second.key);
		assert(conv?.type === "room", "the room is held");
		return renderToStaticMarkup(h(
			RoomsProjectionProvider,
			{ value: projection },
			h(RoomRow, {
				conv,
				unread: 0,
				here: true,
				where: { name: null, mark: undefined },
				home: null,
				phase: "connected",
				bridgedFrom: null,
				onPick: () => {},
				onLeave: () => Promise.resolve(),
				onAbout: () => {},
			}),
		));
	};
	assert(row().includes(retryCountdown(60)), "the wait is said on the room opened");
	store.setRoomMembership(projection, second.key, { state: "joined" });
	assert(!row().includes(retryCountdown(60)), "and not once it has joined");
	update({ failures: [] });
	assertEquals(projection.get().actionRefusals.size, 0, "the wait went with the join that met it");
});
