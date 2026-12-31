// A join its directory refused: what is kept of it, what its retry asks for, and
// what lets it go.
/// <reference lib="dom" />
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../../support/assert.ts";
import { deferred, heldRoom } from "../../../support/viewer.ts";
import { fixture } from "../../../support/session_acts.ts";
import { replacing } from "../../../support/page_globals.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import type { AppActs } from "../../../../web/ui/state/app_acts.ts";
import type { SessionDrafts } from "../../../../web/ui/session/lines/drafts.ts";
import type { RoomsSession } from "../../../../web/ui/session/session.ts";
import { NO_SERVER, RoomsError } from "../../../../lib/error_codes.ts";
import { retryCountdown } from "../../../../lib/text/admission.ts";
import { OPEN_ROOM_POLICY } from "../../../../lib/room/policy.ts";
const state = await import("../../../../web/ui/state/all.ts");
const { activeRefusal } = await import("../../../../web/ui/state/action_refusals.ts");
const { joinRefusalKeys, rememberJoinRefusal, standingRefusedJoins } = await import(
	"../../../../web/ui/state/joining/refused_joins.ts"
);
const { directoryDestinationContext, joinRefusalTarget, roomLinkDestination, submittedRoomDestination } = await import(
	"../../../../web/ui/state/joining/joining.ts"
);
const { RoomsStore } = await import("../../../../web/ui/state/store.ts");
const { addressFields, joinAddress, joinAddressHolds } = await import("../../../../web/ui/state/route_address.ts");
const { privateRoomPolicy } = await import("../../../../web/ui/state/rooms/room_policy.ts");
const { RoomsStoreProvider } = await import("../../../../web/ui/state/use_state.ts");
const { RoomRow } = await import("../../../../web/ui/sidebar/rows.tsx");
const { supervisionReport } = await import("../../../../web/ui/session/supervision_report.ts");
const { AppActsProvider } = await import("../../../../web/ui/state/app_acts.ts");
const { SessionActsProvider } = await import("../../../../web/ui/session/acts.ts");
const { ModalProvider } = await import("../../../../web/ui/behavior/modal.ts");
const { RefusedJoinRow } = await import("../../../../web/ui/sidebar/RefusedJoinRow.tsx");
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
		f.session.requests.createRoom = acquire;
		f.session.requests.roomLink = acquire;
		const joined = await f.acts.join(
			kind === "private"
				? { room: "plans", address: "", policy: privateRoomPolicy() }
				: { room: "plans", address: LINK },
			ADA,
		);
		assertEquals(joined.ok, false);
		const [refused, ...others] = f.tab.store.get().refusedJoins.values();
		assertEquals([refused.room, others.length], [kind === "private" ? "plans" : LINK, 0]);
		await settled();
		await f.acts.retryJoin(refused);
		assertEquals(asked.length, 2);
		assertEquals(asked[1].slice(0, 3), asked[0].slice(0, 3));
		assertEquals(f.tab.store.get().actionRefusals.size, 0);
		assertEquals(f.tab.store.get().refusedJoins.size, 0);
	});
}
for (const ending of ["superseded", "broken"] as const) {
	Deno.test(`a ${ending} retry keeps the refused join and what the card holds`, async () => {
		await using f = fixture();
		const { store } = f.tab;
		const entered = deferred<void>();
		let tries = 0;
		f.session.requests.createRoom = (...args: unknown[]) => {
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
		const kept = () => [...store.get().refusedJoins.values()][0];
		state.editJoin(store, answers);
		await f.acts.join(
			{ room: "plans", address: "", policy: privateRoomPolicy() },
			ADA,
		);
		const refused = kept();
		await settled();
		const retry = f.acts.retryJoin(refused);
		await entered.promise;
		if (ending === "superseded") f.session.openings.dismiss();
		await retry;
		assertEquals(kept().asked, refused.asked, "it can be asked for again");
		assertEquals(kept().text === refused.text, ending === "superseded", "and says what broke it last");
		const { room, nick, roomPreset } = state.answers(store);
		assertEquals([room.value, nick.value, roomPreset.value], ["plans", "ada", "private"]);
		assertEquals(store.get().toasts.length, 0);
	});
}
for (const stage of ["registration", "listing", "snapshot"] as const) {
	Deno.test(`a retry given up during the ${stage} keeps the refused join`, async () => {
		using f = fixture();
		const { store } = f.tab;
		const session = f.session;
		session.requests.createRoom = () => Promise.reject(limited(1));
		await f.acts.join(
			{ room: "plans", address: "", policy: privateRoomPolicy() },
			ADA,
		);
		const [refused] = store.get().refusedJoins.values();
		await settled();
		let gaveUp = 0;
		const giveUp = () => {
			gaveUp += 1;
			session.openings.dismiss();
		};
		session.requests.createRoom = () => Promise.reject(new Error("a room was made after the retry was given up"));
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
		await f.acts.retryJoin(refused);
		await session.openings.close();
		assert(gaveUp > 0, "the retry never reached the stage");
		assertEquals([...store.get().refusedJoins.values()], [refused]);
		assertEquals(store.get().toasts.length, 0);
	});
}
Deno.test("a retry goes to the directory that refused it after home moves", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = f.session;
	const asked: unknown[] = [];
	session.requests.createRoom = (directory) => {
		asked.push(directory);
		return asked.length === 1 ? Promise.reject(limited(1)) : Promise.resolve("room");
	};
	await f.acts.join({ room: "plans", address: "" }, ADA);
	const [refused] = store.get().refusedJoins.values();
	const [held] = f.current.intent.directories;
	held.home = false;
	f.current.intent.directories.push({ ...held, id: "elsewhere", access: "other-directory", home: true });
	await settled();
	await f.acts.retryJoin(refused);
	assertEquals(asked, [f.id, f.id]);
	assertEquals(store.get().refusedJoins.size, 0);
});
Deno.test("a private room refused from the sidebar is kept, held to its wait, and retried as private", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = f.session;
	const asked: unknown[][] = [];
	let ms = 60000;
	session.requests.createRoom = (...args) => {
		asked.push(args.slice(0, 3));
		return ms > 0 ? Promise.reject(limited(ms)) : Promise.resolve("room");
	};
	const policy = privateRoomPolicy();
	await f.acts.openManagedRoom(f.id, "plans", policy);
	await f.acts.openManagedRoom(f.id, "plans", policy);
	assertEquals([asked.length, store.get().toasts.length], [1, 0], "a wait is kept, and said on the row");
	store.set({ actionRefusals: new Map() });
	ms = 0;
	const [refused] = store.get().refusedJoins.values();
	await f.acts.retryJoin(refused);
	assertEquals(asked, [[f.id, "plans", policy], [f.id, "plans", policy]]);
	assertEquals(store.get().refusedJoins.size, 0);
});
Deno.test("a join given up before its refusal keeps the wait and offers no retry", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = f.session;
	session.requests.createRoom = () => {
		session.openings.dismiss();
		return Promise.reject(limited(60000));
	};
	const joined = await f.acts.join({ room: "plans", address: "" }, ADA);
	assertEquals(joined, { ok: false, code: null, text: "" });
	await session.openings.close();
	assertEquals([store.get().refusedJoins.size, store.get().actionRefusals.size], [0, 1]);
});
Deno.test("a directory that answers clears the wait it asked for once that has run out", async () => {
	for (const [ms, left] of [[1, 0], [60000, 1]]) {
		using f = fixture();
		const { store } = f.tab;
		rememberJoinRefusal(
			store,
			f.id,
			"",
			limited(ms),
		);
		assertEquals(store.get().actionRefusals.size, 1);
		await settled();
		assertEquals(await f.acts.reachDirectory("", ADA), "");
		assertEquals(store.get().actionRefusals.size, left);
	}
});
Deno.test("a join that needs a Rooms server comes back with its name and access", async () => {
	using f = fixture();
	const { store } = f.tab;
	f.session.requests.createRoom = () => Promise.reject(new RoomsError(NO_SERVER, ""));
	store.set({ server: null });
	using _location = replacing(globalThis, "location", { search: "" });
	const typed = { room: "plans", nick: "ada", roomPreset: "private" as const };
	state.editJoin(store, typed);
	await f.acts.join({ room: "plans", address: "", policy: privateRoomPolicy() }, ADA);
	const resume = new URL(store.get().serverAsk!.resume!, "https://rooms.test");
	assertEquals(Object.fromEntries(addressFields(resume)), { room: "plans", nick: "ada", private: "1" });
	assert(joinAddressHolds(resume, state.answers(store)), "the reload brings the card back whole");
	state.editJoin(store, { room: "other" });
	assert(!joinAddressHolds(resume, state.answers(store)), "but not what was typed since");
	await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
	const made = new URL(store.get().serverAsk!.resume!, "https://rooms.test");
	assertEquals([made.pathname, addressFields(made).get("room"), addressFields(made).get("private")], [
		"/join",
		"plans",
		"1",
	]);
});

for (const scope of ["join", "room-join"] as const) {
	Deno.test(`a refused link nobody named is said on the card and kept to retry, scope=${scope}`, async () => {
		await using f = fixture();
		const { store } = f.tab;
		const asked: unknown[] = [];
		f.session.requests.roomLink = (...args) => {
			asked.push(args.slice(0, 3));
			return asked.length === 1 ? Promise.reject(limited(1, scope)) : Promise.resolve("room");
		};
		const context = directoryDestinationContext(null, null, () => null);
		// The room field still shows a name remembered from the join before.
		const destination = submittedRoomDestination(LINK, "lobby", "recent", false, "open");
		const target = joinRefusalTarget(destination, context, () => null);
		await f.acts.join(destination, ADA);
		const refusals = store.get().actionRefusals;
		assert(
			activeRefusal(refusals, joinRefusalKeys(target.directory, target.room)) != null,
			"the card finds it",
		);
		const [refused] = store.get().refusedJoins.values();
		assertEquals([refused.directory, refused.room], [target.directory, LINK]);
		await settled();
		await f.acts.retryJoin(refused);
		assertEquals(asked[1], asked[0]);
		assertEquals([store.get().refusedJoins.size, store.get().actionRefusals.size], [0, 0]);
	});
}
Deno.test("a retry keeps a nickname changed since the refusal", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = f.session;
	const names: unknown[] = [];
	session.requests.roomLink = (_directory, _uri, _name, { nick }) => {
		names.push(nick);
		return Promise.reject(limited(1, "room-join"));
	};
	const at = roomLinkDestination(LINK, "")!.directory;
	const nickAt = (nick: string, requestedNick = nick, requestedAllocation: "exact" | "automatic" = "exact") => {
		const dirs = new Map(store.get().dirs);
		dirs.set(at, { ...dirs.get(f.id)!, id: at, nick, requestedNick, requestedAllocation });
		store.set({ dirs });
	};
	nickAt("ada");
	await f.acts.join({ room: "plans", address: LINK }, { kind: "exact", name: "bee" });
	const [first] = store.get().refusedJoins.values();
	await settled();
	await f.acts.retryJoin(first);
	nickAt("grace");
	const [second] = store.get().refusedJoins.values();
	await settled();
	await f.acts.retryJoin(second);
	// A name the directory assigned stays its to assign.
	nickAt("river-2", "river", "automatic");
	const [third] = store.get().refusedJoins.values();
	await settled();
	await f.acts.retryJoin(third);
	assertEquals(names, [
		...["bee", "bee", "grace"].map((name) => ({ kind: "exact", name })),
		{ kind: "automatic", base: "river" },
	]);
});
Deno.test("a Connect the reader gave up on says nothing", async () => {
	using f = fixture();
	const session = f.session;
	session.requests.directory = (_id, _route, _nick, _home, signal) => {
		session.openings.dismiss();
		return Promise.reject(signal!.reason);
	};
	assertEquals(await f.acts.reachDirectory("ocapn://elsewhere.iroh", ADA), "");
});
Deno.test("a link typed in the room's field comes back in the address's", () => {
	const store = new RoomsStore();
	state.editJoin(store, { room: LINK, nick: "ada" });
	const answers = state.answers(store);
	using _location = replacing(globalThis, "location", { search: "" });
	const at = new URL(joinAddress({ address: LINK, nick: "ada" }), "http://rooms.example");
	assertEquals(joinAddressHolds(at, answers), true);
	assertEquals(joinAddressHolds(new URL(joinAddress({ nick: "ada" }), at), answers), false);
});

/** The controller's session in an open room, able to send what the composer holds. */
function composing(f: ReturnType<typeof fixture>): RoomsSession {
	const { session, tab: { store } } = f;
	const here = state.ensureRoom(store, f.id, "here", { persistId: "here" });
	state.switchTo(store, here.key);
	session.requests.roomEnteredBy = () => Promise.resolve(null);
	return Object.assign(session, {
		pending: [],
		drafts: fakeHandle<SessionDrafts>({
			failure: () => undefined,
			stage() {},
			sync() {},
			flush: () => Promise.resolve(),
		}),
	});
}
async function sends(f: ReturnType<typeof fixture>, line: string): Promise<void> {
	f.acts.setDraft(line);
	f.acts.send();
	await settled();
}
for (const command of ["/join plans", `/join ${LINK}`]) {
	Deno.test(`a wait ${command.slice(0, 11)} met holds no line of the room it was typed in, and is kept to retry`, async () => {
		using f = fixture();
		const { store } = f.tab;
		const session = composing(f);
		let now = performance.now();
		using _clock = replacing(performance, "now", () => now);
		let asked = 0;
		const refuse = () => {
			asked++;
			return Promise.reject(limited(60000));
		};
		Object.assign(session.requests, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
		for (let press = 0; press < 2; press++) {
			await sends(f, command);
			now += 40000;
		}
		assertEquals(asked, 1, "the wait is kept, not asked through");
		assertEquals([...store.get().actionRefusals.keys()].filter((key) => key.startsWith("send:")), []);
		const said = state.historyOf(store, store.get().activeKey!).filter((row) => row.kind === "sys").map((
			row,
		) => row.text);
		assertEquals(said.map((text) => /in (\d+)s/.exec(text)?.[1]), ["60", "20"], "each says the time left");
		assertEquals(state.draftFor(store).text, command, "and the command is offered again");
		assertEquals(standingRefusedJoins(store.get()).length, 1);
		assertEquals(store.get().toasts.length, 0);
	});
	Deno.test(`a ${command.slice(0, 11)} given up for another conversation says nothing`, async () => {
		using f = fixture();
		const { store } = f.tab;
		const session = composing(f);
		const leave = () => {
			session.openings.dismiss();
			return Promise.reject(new DOMException("given up", "AbortError"));
		};
		Object.assign(session.requests, { publicRoom: leave, createRoom: leave, roomLink: leave });
		await sends(f, command);
		assertEquals(
			state.historyOf(store, store.get().activeKey!).filter((row) => row.kind === "sys").length,
			0,
		);
		assertEquals([store.get().toasts.length, store.get().refusedJoins.size], [0, 0]);
	});
}
Deno.test("a kept join says why it was refused last, whoever asked again", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = composing(f);
	const refusing = (error: Error) => {
		const refuse = () => Promise.reject(error);
		Object.assign(session.requests, { publicRoom: refuse, createRoom: refuse, roomLink: refuse });
	};
	const why = () => standingRefusedJoins(store.get()).map((join) => join.text);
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
		const { store } = f.tab;
		const created: string[] = [];
		let refusal: Error = limited(1);
		f.session.requests.createRoom = (_directory, _room, policy) => {
			created.push(policy.visibility);
			return Promise.reject(refusal);
		};
		const open = { room: "plans", address: "", policy: OPEN_ROOM_POLICY };
		if (first === "the card") await f.acts.join(open, ADA);
		else await f.acts.openManagedRoom(f.id, "plans", OPEN_ROOM_POLICY);
		await settled();
		refusal = new Error("the route broke");
		const { run } = f.session.requests;
		// A nickname changed on the way is asked of the directory first.
		if (second === "directory") f.session.requests.run = () => Promise.reject(refusal);
		const nick = { kind: "exact", name: second === "directory" ? "bee" : "ada" } as const;
		await f.acts.join({ ...open, policy: privateRoomPolicy() }, nick);
		f.session.requests.run = run;
		const [kept, ...others] = standingRefusedJoins(store.get());
		assertEquals(others, []);
		await f.acts.retryJoin(kept);
		const asked = second === "room" ? ["secret", "secret"] : ["secret"];
		assertEquals(created, [OPEN_ROOM_POLICY.visibility, ...asked], `${first}, then refused by the ${second}`);
	}
});
Deno.test("a name typed with a space around it is one refused join, answered when it lands", async () => {
	using f = fixture();
	const { store } = f.tab;
	const createRoom = f.session.requests.createRoom;
	f.session.requests.createRoom = () => Promise.reject(limited(1));
	const asked = { room: "plans ", address: "", policy: privateRoomPolicy() };
	await f.acts.join(asked, ADA);
	assertEquals(standingRefusedJoins(store.get()).map((join) => join.room), ["plans "]);
	await settled();
	f.session.requests.createRoom = createRoom;
	await f.acts.join(asked, ADA);
	assertEquals(store.get().refusedJoins.size, 0);
});
Deno.test("a room asked for as private and then as open is retried as open", async () => {
	using f = fixture();
	const { store } = f.tab;
	const created: string[] = [];
	f.session.requests.createRoom = (_directory, _room, policy) => {
		created.push(policy.visibility);
		return Promise.reject(new Error("the route broke"));
	};
	await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
	await f.acts.pickRoom(f.id, "plans");
	const [kept, ...others] = standingRefusedJoins(store.get());
	assertEquals(others, []);
	await f.acts.retryJoin(kept);
	assertEquals(created, ["secret", OPEN_ROOM_POLICY.visibility, OPEN_ROOM_POLICY.visibility]);
});
Deno.test("a refused link is answered by the same link, whatever name or door it is given", async () => {
	for (const way of ["card", "command"]) {
		using f = fixture();
		const { store } = f.tab;
		const session = composing(f);
		const roomLink = session.requests.roomLink;
		session.requests.roomLink = () => Promise.reject(limited(1));
		await f.acts.join({ room: "", address: LINK }, ADA);
		assertEquals(store.get().refusedJoins.size, 1);
		await settled();
		session.requests.roomLink = roomLink;
		if (way === "card") {
			await f.acts.join({ room: "garden", address: LINK }, ADA);
		} else {
			await sends(f, `/join ${LINK}`);
		}
		assertEquals(store.get().refusedJoins.size, 0, way);
	}
});
Deno.test("a refused link is not taken for a room of the same name", async () => {
	using f = fixture();
	const { store } = f.tab;
	const session = f.session;
	state.ensureRoom(store, f.id, "lobby", { persistId: "lobby" });
	session.requests.roomLink = () => Promise.reject(limited(1));
	await f.acts.join({ room: "lobby", address: LINK }, ADA);
	assertEquals(standingRefusedJoins(store.get()).length, 1, "a held room of that name does not answer it");
	await settled();
	await f.acts.join({ room: "lobby", address: "" }, ADA);
	assertEquals(standingRefusedJoins(store.get()).length, 1, "nor does joining one");
});
for (const shown of [true, false]) {
	Deno.test(`a private room that could not be made is kept to retry, sidebar ${shown ? "shown" : "hidden"}`, async () => {
		using f = fixture();
		const { store } = f.tab;
		const session = f.session;
		store.set({ mobile: false, railOpen: shown });
		const createRoom = session.requests.createRoom;
		session.requests.createRoom = () => Promise.reject(new Error("the route broke"));
		const policy = privateRoomPolicy();
		await f.acts.openManagedRoom(f.id, "plans", policy);
		const [refused] = standingRefusedJoins(store.get());
		assertEquals([refused.room, refused.asked], ["plans", { policy }]);
		assert(refused.text !== "", "with why");
		assertEquals(store.get().toasts.map((toast) => toast.text.includes("plans")), shown ? [] : [true]);
		session.requests.createRoom = createRoom;
		await f.acts.retryJoin(refused);
		assertEquals(store.get().refusedJoins.size, 0);
	});
}
Deno.test("a refused join shows why and holds its retry through the wait", async () => {
	await using f = fixture();
	const { store } = f.tab;
	store.api.getInitialState = store.api.getState;
	const drawn = () =>
		renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: store },
				h(
					AppActsProvider,
					{ value: fakeHandle<AppActs>({}) },
					h(SessionActsProvider, { value: f.acts }, h(RefusedJoinRow, { onCard: null })),
				),
			),
		);
	const retry = (markup: string) => markup.match(/<button[^>]*>(?:(?!<button).)*Retry join/)?.[0] ?? "";
	f.session.requests.createRoom = () => Promise.reject(limited(60));
	await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
	const [{ text }] = store.get().refusedJoins.values();
	const waiting = drawn();
	assert(text !== "" && waiting.includes(text) && waiting.includes("retry-countdown"), waiting);
	assert(retry(waiting).includes("disabled"), "the retry waits");
	await new Promise((resolve) => setTimeout(resolve, 80));
	const over = drawn();
	assert(over.includes(text) && !over.includes("retry-countdown"), "the reason stays once the wait is over");
	assert(retry(over) !== "" && !retry(over).includes("disabled"), "and the retry can be pressed");
});
Deno.test("a retry spends only the answers that asked for it", () => {
	const { store } = fixture().tab;
	const asked = { room: "plans", address: "" };
	const elsewhere = { room: "plans", address: "ocapn://elsewhere.iroh", nick: "bee", roomPreset: "private" as const };
	state.editJoin(store, elsewhere);
	state.joinSpent(store, asked);
	const kept = state.answers(store);
	assertEquals([kept.address.value, kept.nick.value, kept.roomPreset.value], [
		elsewhere.address,
		elsewhere.nick,
		"private",
	]);
	state.editJoin(store, { address: "" });
	state.joinSpent(store, asked);
	assertEquals([state.answers(store).nick.value, state.answers(store).roomPreset.value], ["", "open"]);
});
Deno.test("a private room refused under a held room's name says so in a notice", async () => {
	using f = fixture();
	const { store } = f.tab;
	store.set({ mobile: false, railOpen: true });
	state.ensureRoom(store, f.id, "plans", { persistId: "plans" });
	f.session.requests.createRoom = () => Promise.reject(new Error("the route broke"));
	await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
	assertEquals(standingRefusedJoins(store.get()).length, 0);
	assertEquals(store.get().toasts.map((toast) => toast.text.includes("plans")), [true]);
});
Deno.test("a retry refused with the sidebar hidden is said in a notice", async () => {
	using f = fixture();
	const { store } = f.tab;
	store.set({ mobile: false, railOpen: true });
	f.session.requests.createRoom = () => Promise.reject(new Error("the route broke"));
	f.session.requests.roomLink = () => Promise.reject(new Error("the route broke"));
	await f.acts.openManagedRoom(f.id, "plans", privateRoomPolicy());
	const asked = { destination: { room: "atlas", address: LINK }, nick: { kind: "exact" as const, name: "ada" } };
	rememberJoinRefusal(store, roomLinkDestination(LINK, "")!.directory, LINK, limited(1), asked);
	await settled();
	assertEquals(store.get().toasts.length, 0, "the sidebar says them while it is shown");
	store.set({ railOpen: false });
	for (const refused of standingRefusedJoins(store.get())) {
		assertEquals(await f.acts.retryJoin(refused), false);
	}
	const said = store.get().toasts.map((toast) => toast.text);
	assertEquals(said.length, 2);
	assert(said.some((text) => text.includes("plans")) && said.some((text) => text.includes("atlas")), said.join());
	assertEquals(standingRefusedJoins(store.get()).length, 2, "both are still offered");
});

Deno.test("a directory's wait is said on each room it holds", async () => {
	await using f = fixture();
	const { store } = f.tab;
	const [first, second] = ["one", "two"].map((name) => {
		f.session.current?.intent.conversations.push(heldRoom({ id: name, name, directory: f.id }));
		return state.ensureRoom(store, f.id, name, { persistId: name });
	});
	const said = () => activeRefusal(store.get().actionRefusals, joinRefusalKeys(f.id, "two"))?.target?.room;
	rememberJoinRefusal(store, f.id, first.id, limited(60_000));
	assertEquals(said(), "one");
	await f.acts.pickRoom(f.id, second.id, second.key);
	assertEquals(said(), "two", "opening it says why it is not joined");
	assertEquals(store.get().refusedJoins.size, 0, "a held room is no join to retry");
});

Deno.test("a room that joined says nothing of its directory's wait, which goes once the join it met is over", async () => {
	await using f = fixture();
	const { store } = f.tab;
	const [, second] = ["one", "two"].map((name) => {
		f.session.current?.intent.conversations.push(heldRoom({ id: name, name, directory: f.id }));
		return state.ensureRoom(store, f.id, name, { persistId: name });
	});
	const update = supervisionReport(store, () => {});
	const failure = limited(60_000);
	const { message: reason, code, detail } = failure;
	const told = { status: -12, reason, code, detail, retryAfterMs: 60_000, scope: "join", owner: "directory" };
	update({ failures: [{ target: { kind: "room", id: "one" }, reason, failure: told }] });
	await f.acts.pickRoom(f.id, second.id, second.key);
	store.api.getInitialState = store.api.getState;
	const row = () => {
		const conv = state.getConv(store, second.key);
		assert(conv?.type === "room", "the room is held");
		return renderToStaticMarkup(h(
			RoomsStoreProvider,
			{ value: store },
			h(
				AppActsProvider,
				{ value: {} as never },
				h(
					SessionActsProvider,
					{ value: f.acts },
					h(
						ModalProvider,
						null,
						h(RoomRow, {
							conv,
							unread: 0,
							here: true,
							where: { name: null, mark: undefined },
							home: null,
							phase: "connected",
							bridgedFrom: null,
							onPick: () => {},
							onAbout: () => {},
						}),
					),
				),
			),
		));
	};
	assert(row().includes(retryCountdown(60)), "the wait is said on the room opened");
	state.setRoomMembership(store, second.key, { state: "joined" });
	assert(!row().includes(retryCountdown(60)), "and not once it has joined");
	update({ failures: [] });
	assertEquals(store.get().actionRefusals.size, 0, "the wait went with the join that met it");
});
