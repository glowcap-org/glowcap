// Refusals preserve intent and isolate room cooldowns. Expiry schedules nothing.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { createElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
import { RoomsError } from "../lib/error_codes.ts";
import {
	type ActionRefusal,
	activeRefusal,
	clearRefusal,
	dismissRefusal,
	dismissRefusedJoin,
	joinLanded,
	joinRefusalKeys,
	type JoinTarget,
	keepRefusedJoin,
	remaining,
	rememberJoinRefusal,
	rememberRefusal,
} from "../web/ui/rooms/admission_feedback.ts";
import { refusalBesideCountdown } from "../lib/text/failure.ts";
import { initializeApplication } from "./support/application.ts";
const { PageProjection } = await import("../web/ui/store/projection.ts");
const { membershipStatus } = await import("../web/ui/session/managed/rooms/membership_status.ts");
const store = await import("../web/ui/store.ts");
const { RoomsPage } = await import("../web/ui/page.ts");
const { named } = await import("../web/ui/store/intent.ts");
const { dirId } = await import("../web/ui/rooms/directory.ts");
const { ActionFeedback, useActionCooldown } = await import("../web/ui/controls/ActionFeedback.tsx");
const { reloadLosesWork } = await import("../web/ui/store/build_reload.ts");
const { privateRoomPolicy } = await import("../web/ui/rooms/room_policy.ts");
const { JoinRefusal } = await import("../web/ui/sidebar/JoinRefusal.tsx");
const { JoinFeedback } = await import("../web/ui/cards/JoinFeedback.tsx");
const { RoomsSessionProvider } = await import("../web/ui/controller/session.ts");
const { RoomsBrowserProvider } = await import("../web/ui/controller/browser.ts");
const { refusedRoomLink } = await import("../lib/text/admission.ts");
const { RoomsProjectionProvider } = await import("../web/ui/hooks.ts");

const limited = (scope = "join") =>
	new RoomsError("rate-limited", `retry-after-ms=60000; scope=${scope}; owner=directory`);
/** `error` as the membership worker reports it against `target`. */
const reported = (
	target: { kind: "directory" | "discovery" | "room"; id: string },
	error: RoomsError,
	reason = error.message,
) => ({
	target,
	reason,
	failure: {
		status: -12,
		reason,
		code: error.code,
		detail: error.detail,
		retryAfterMs: error.retryAfterMs,
		scope: error.retryScope,
		owner: "directory",
	},
});
function draw(projection: InstanceType<typeof PageProjection>, drawn: ReactNode): string {
	// Server rendering reads the fixture state as its initial snapshot.
	projection.api.getInitialState = projection.api.getState;
	return renderToStaticMarkup(createElement(RoomsProjectionProvider, { value: projection }, drawn));
}
const drawSidebar = (projection: InstanceType<typeof PageProjection>, onCard: JoinTarget | null = null) =>
	draw(
		projection,
		createElement(
			RoomsSessionProvider,
			{ value: {} as never },
			createElement(RoomsBrowserProvider, { value: {} as never }, createElement(JoinRefusal, { onCard })),
		),
	);

Deno.test("membership snapshots cannot renew expired advice or clear a newer gesture", () => {
	const descriptor = Object.getOwnPropertyDescriptor(performance, "now");
	let now = 0;
	Object.defineProperty(performance, "now", { configurable: true, value: () => now });
	try {
		const projection = new PageProjection();
		let reports = 0;
		const update = membershipStatus(projection, () => reports++);
		const failure = {
			target: { kind: "directory", id: "directory" },
			reason: "rate-limited: retry-after-ms=1000; scope=join",
			failure: {
				status: -12,
				reason: "rate-limited: retry-after-ms=1000; scope=join",
				code: "rate-limited",
				detail: "retry-after-ms=1000; scope=join",
				retryAfterMs: 1000,
				scope: "join",
				owner: null,
			},
		};
		update({ failures: [failure] });
		const original = projection.get().actionRefusals.get("join:directory")!;
		assertEquals(original.until, 1000);
		now = 1001;
		update({ failures: [failure] });
		assert(projection.get().actionRefusals.get("join:directory") === original, "snapshot renewed expired advice");
		assertEquals(remaining(original), 0);
		rememberJoinRefusal(projection, "directory", "room", failure.failure);
		const gesture = projection.get().actionRefusals.get("join:directory")!;
		assert(gesture !== original, "new explicit gesture did not acquire its own feedback");
		update({ failures: [failure] });
		update({ failures: [] });
		assert(projection.get().actionRefusals.get("join:directory") === gesture, "old report cleared newer feedback");
		now = 2002;
		update({ failures: [failure] });
		assertEquals(projection.get().actionRefusals.get("join:directory")?.until, 3002);
		assertEquals(reports, 2, "unchanged reports must not grow the journal");
		update({ failures: [] });
		assertEquals(projection.get().actionRefusals.size, 0);
	} finally {
		if (descriptor == null) Reflect.deleteProperty(performance, "now");
		else Object.defineProperty(performance, "now", descriptor);
	}
});
Deno.test("a directory's registration failure is told once each time it stops, and again as it resumes", () => {
	const told: [string, boolean][] = [];
	const update = membershipStatus(new PageProjection(), () => {}, (id, error) => told.push([id, error != null]));
	const failed = { failures: [reported({ kind: "directory", id: "directory" }, limited())] };
	update(failed);
	update(failed);
	assertEquals(told, [["directory", true]], "a report that repeats a failure is not another one");
	update({ failures: [] });
	update(failed);
	assertEquals(
		told,
		[["directory", true], ["directory", false], ["directory", true]],
		"a retry that ran and failed is told",
	);
});
Deno.test("a directory asked for no nickname is disconnected by its listing alone", () => {
	const projection = new PageProjection();
	const id = dirId("directory");
	store.openDir(projection, id, "");
	const update = membershipStatus(projection, () => {});
	const failed = {
		failures: [reported({ kind: "discovery", id }, new RoomsError("session-restoration-failed", ""))],
	};
	store.patchDir(projection, id, { requestedNick: "ada" });
	update(failed);
	assertEquals(projection.get().dirs.get(id)?.session, "connecting", "a nickname's registration says it instead");
	store.patchDir(projection, id, { requestedNick: "" });
	update(failed);
	assertEquals(projection.get().dirs.get(id)?.session, "disconnected");
});
Deno.test("a dismissed refusal keeps its cooldown, and another try says it again", () => {
	const projection = new PageProjection();
	const wait = limited("room-join");
	rememberJoinRefusal(projection, "directory", "room", wait);
	const key = joinRefusalKeys("directory", "room")[1];
	const until = projection.get().actionRefusals.get(key)!.until;
	dismissRefusal(projection, key);
	const dismissed = projection.get().actionRefusals.get(key)!;
	assertEquals([dismissed.dismissed, dismissed.until], [true, until], "the row goes and the wait stays");
	rememberJoinRefusal(projection, "directory", "room", wait);
	const again = projection.get().actionRefusals.get(key)!;
	assertEquals([again.dismissed, again.until], [undefined, until], "the next try is answered, not extended");
	rememberRefusal(projection, "join:other", new RoomsError("admission-busy", ""), { directory: "other", room: "a" });
	dismissRefusal(projection, "join:other");
	assertEquals(projection.get().actionRefusals.has("join:other"), false, "one with no wait is gone");
});
Deno.test("a wait over a whole directory is said for the room asked for last", () => {
	const projection = new PageProjection();
	const standing = () => projection.get().actionRefusals.get("join:directory")!;
	rememberJoinRefusal(projection, "directory", "a", limited());
	const first = standing();
	rememberJoinRefusal(projection, "directory", "a", limited());
	assert(standing() === first, "the same room asked for again changes nothing");
	rememberJoinRefusal(projection, "directory", "b", limited());
	assertEquals([standing().target?.room, standing().until], ["b", first.until], "b is answered, for the time left");
	const asked = standing();
	// A report about another room comes from no gesture, so it moves nothing.
	membershipStatus(projection, () => {})({
		failures: [reported({ kind: "directory", id: "directory" }, limited())],
	});
	assert(standing() === asked, "a background report took the wait from the room asked for");
});
Deno.test("a report about another room leaves a standing wait with the room it was said for", () => {
	const projection = new PageProjection();
	const directory = dirId("directory");
	store.openDir(projection, directory, "directory");
	const other = store.ensureRoom(projection, directory, "b", { persistId: "other" });
	rememberJoinRefusal(projection, "directory", "a", limited());
	const asked = projection.get().actionRefusals.get("join:directory");
	assertEquals(asked?.target?.room, "a");
	membershipStatus(projection, () => {})({
		failures: [reported({ kind: "room", id: "other" }, limited())],
	});
	assert(projection.get().actionRefusals.get("join:directory") === asked, "the report took the wait");
	store.forgetConv(projection, other.key);
});
Deno.test("a refused join outlasts every report about its directory", () => {
	const projection = new PageProjection();
	const asked = { destination: { room: "a", address: "" }, nick: { kind: "exact", name: "ada" } } as const;
	const kept = () => [...projection.get().refusedJoins.values()].map((join) => [join.room, join.asked]);
	rememberJoinRefusal(projection, "directory", "a", limited(), asked);
	// Reaching the directory again meets the same wait and names no room.
	rememberJoinRefusal(projection, "directory", "", limited());
	assertEquals(projection.get().actionRefusals.get("join:directory")?.target?.room, "a");
	clearRefusal(projection, "join:directory");
	// The membership worker refuses another room, then stops saying so.
	rememberJoinRefusal(projection, "directory", "b", limited());
	clearRefusal(projection, "join:directory");
	assertEquals(kept(), [["a", asked]]);
	dismissRefusedJoin(projection, { directory: "directory", room: "A" });
	assertEquals(kept(), []);
});
Deno.test("the sidebar offers the last refused join until its room is held", () => {
	const page = new RoomsPage();
	const { projection } = page;
	const directory = dirId("directory");
	const drawn = (onCard: JoinTarget | null = null) => drawSidebar(projection, onCard);
	rememberJoinRefusal(projection, directory, "plans", limited(), null);
	assert(drawn().includes("retry-countdown"), "it waits with a countdown");
	// Another room takes the wait, and then the wait goes.
	rememberJoinRefusal(projection, directory, "other", limited());
	clearRefusal(projection, "join:directory");
	const after = drawn();
	assert(after.includes("plans") && after.includes("Retry join"), "the join is still offered");
	assert(after.includes("rate-limited"), "with why it was refused");
	assertEquals(drawn({ directory, room: "Plans" }), "", "the join card names that room, so it says why");
	const onCard = (answered: boolean) =>
		draw(projection, createElement(JoinFeedback, { target: { directory, room: "Plans" }, answered }));
	assert(onCard(false).includes("rate-limited"), "the card gives the kept reason");
	assertEquals(onCard(true), "", "and not while it tries again");
	assert(drawn({ directory, room: "lobby" }).includes("plans"), "a card asking for another room says nothing of it");
	projection.set({ convs: new Map([["r", { type: "room", key: "r", dir: directory, id: "plans" } as never]]) });
	assertEquals(drawn(), "", "a held room says its own standing");
});
Deno.test("a dismissed refusal says nothing once its wait is over", () => {
	const refusal = {
		text: "The directory is busy.",
		failure: new RoomsError("rate-limited", ""),
		target: { directory: "directory", room: "room" },
	};
	const drawn = (entry: Partial<ActionRefusal>) => {
		const projection = new PageProjection();
		projection.set({ actionRefusals: new Map([["join", { ...refusal, until: null, ...entry }]]) });
		return draw(projection, createElement(ActionFeedback, { action: "join" }));
	};
	const over = performance.now() - 1;
	assert(drawn({ until: over }).includes(refusal.text), "one nobody put away still stands");
	assertEquals(drawn({ until: over, dismissed: true }), "");
	assert(
		drawn({ until: performance.now() + 60_000, dismissed: true }).includes(refusal.text),
		"the card says why its button waits",
	);
});
Deno.test("a wait that is over speaks on the join card only for the room it was said of", () => {
	const directory = dirId("directory");
	const text = "The directory is busy.";
	const drawn = (room: string, entry: Partial<ActionRefusal>, answered = false, said = "b") => {
		const projection = new PageProjection();
		keepRefusedJoin(projection, { directory, room: "a", asked: null, text: "a was refused" });
		const wait = { text, failure: new RoomsError("rate-limited", ""), target: { directory, room: said } };
		projection.set({
			actionRefusals: new Map([[joinRefusalKeys(directory, "b")[0], { ...wait, until: null, ...entry }]]),
		});
		return draw(projection, createElement(JoinFeedback, { target: { directory, room }, answered }));
	};
	const until = performance.now() + 60_000;
	assert(drawn("never", { until }).includes(text), "a running wait holds every room");
	assert(drawn("b", {}).includes(text), "one over still speaks for its own room");
	assertEquals(drawn("never", {}), "", "a room never refused is not blamed");
	assert(drawn("a", {}).includes("a was refused"), "another room says its own reason");
	assert(drawn("a", { dismissed: true }).includes("a was refused"), "dismissing b leaves a its reason");
	assertEquals(drawn("b", { dismissed: true }), "");
	assert(drawn("a", {}, false, "a").includes("a was refused"), "a newer reason replaces the wait it followed");
	assertEquals(drawn("b", {}, true), "", "the card's own answer replaces one over");
	assert(drawn("b", { until }, true).includes(text), "a running wait is still counted down beside it");
});
Deno.test("a directory's wait holds only the row it is said on", () => {
	const projection = new PageProjection();
	rememberJoinRefusal(projection, "directory", "b", limited());
	const wait = (room: string) => {
		const Wait = () => {
			const left = useActionCooldown(joinRefusalKeys("directory", room), { directory: "directory", room });
			return left > 0 ? "true" : "false";
		};
		return draw(projection, createElement(Wait));
	};
	assertEquals([wait("b"), wait("a")], ["true", "false"], "a press on the other row brings the wait there");
});
// The membership worker reports a refused re-entry against the room's own
// row, and the row's feedback reads that row's keys and target (`RoomRow`).
const ROOM_JOIN = new RoomsError("rate-limited", "retry-after-ms=9239; scope=room-join; owner=directory");
const REPORTED = { bare: ROOM_JOIN.message, "broken call": `glowcap error -12: ${ROOM_JOIN.message}` };
for (const [shape, reason] of Object.entries(REPORTED)) {
	Deno.test(`a ${shape} room-join refusal from the membership worker lands on its room row`, async () => {
		// A room's opening policy comes from Rust.
		await initializeApplication();
		const page = new RoomsPage();
		const directory = dirId("directory");
		store.openDir(page.projection, directory, "127.0.0.1:1");
		const room = store.ensureRoom(page.projection, directory, "admission", { persistId: "admission-id" });
		membershipStatus(page.projection, () => {})({
			failures: [reported({ kind: "room", id: "admission-id" }, ROOM_JOIN, reason)],
		});
		const refusal = activeRefusal(page.projection.get().actionRefusals, joinRefusalKeys(room.dir, room.id));
		assertEquals(refusal?.target, { directory: room.dir, room: room.id });
		assertEquals(refusal?.text, refusalBesideCountdown(ROOM_JOIN));
		assert(remaining(refusal) > 0, "the row shows no countdown");
	});
}
Deno.test("room quota preserves draft and does not block another room or directory", () => {
	const projection = new PageProjection();
	const drafts = projection.get().drafts;
	const room = new RoomsError("rate-limited", "retry-after-ms=1000; scope=room-join");
	rememberJoinRefusal(projection, "directory", "Garden", room);
	const same = activeRefusal(projection.get().actionRefusals, joinRefusalKeys("directory", "Garden"));
	assert(remaining(same) > 0, "original room has cooldown");
	assertEquals(activeRefusal(projection.get().actionRefusals, joinRefusalKeys("directory", "Other")), undefined);
	assertEquals(
		activeRefusal(projection.get().actionRefusals, joinRefusalKeys("other-directory", "Garden")),
		undefined,
	);
	rememberJoinRefusal(projection, "directory", "Garden", room);
	assertEquals(
		activeRefusal(projection.get().actionRefusals, joinRefusalKeys("directory", "Garden"))?.until,
		same?.until,
	);
	assert(projection.get().drafts === drafts, "refusal must preserve exact draft custody");
	assertEquals(remaining(same, same!.until! + 1), 0);
	const aggregate = new RoomsError("rate-limited", "retry-after-ms=2000; scope=join");
	rememberJoinRefusal(projection, "directory", "Garden", aggregate);
	assert(
		remaining(activeRefusal(projection.get().actionRefusals, joinRefusalKeys("directory", "Other"))) > 0,
		"aggregate applies across rooms",
	);
});
Deno.test("malformed advice cannot create a timer and capacity cannot invent a delay", () => {
	const projection = new PageProjection();
	rememberRefusal(projection, "send:one", new RoomsError("rate-limited", "retry-after-ms=999999999; scope=message"));
	assertEquals(remaining(projection.get().actionRefusals.get("send:one")), 0);
	clearRefusal(projection, "send:one");
	rememberRefusal(projection, "send:one", new RoomsError("admission-busy", "accounting full"));
	assertEquals(projection.get().actionRefusals.get("send:one")?.until, null);
	assertEquals(rememberRefusal(projection, "send:two", new Error("unknown retry-after-ms=1000")), false);
	assertEquals(
		rememberRefusal(projection, "send:large", new RoomsError("request-too-large", "scope=message-bytes")),
		true,
	);
	assertEquals(projection.get().actionRefusals.get("send:large")?.until, null);
	const attributed = new RoomsError("rate-limited", "retry-after-ms=1000; scope=room-join; owner=directory");
	assertEquals(attributed.retryAfterMs, 1000);
	assertEquals(attributed.retryScope, "room-join");
	for (const owner of ["unknown", "session; owner=http"]) {
		assertEquals(
			new RoomsError("rate-limited", `retry-after-ms=1000; scope=join; owner=${owner}`).retryAfterMs,
			null,
		);
	}
});

Deno.test("a room that lands leaves a wait its whole directory asked for", () => {
	const projection = new PageProjection();
	rememberJoinRefusal(projection, "directory", "plans", limited());
	joinLanded(projection, "directory", "plans");
	const refusal = activeRefusal(projection.get().actionRefusals, joinRefusalKeys("directory", "other"));
	assert(refusal != null && remaining(refusal) > 0, "another room there is still held to the wait");
	assertEquals(projection.get().refusedJoins.size, 0);
});

Deno.test("a join's answers stand until the reader types others or arrives another way", () => {
	const projection = new PageProjection();
	store.editJoin(projection, { room: "plans", roomPreset: "private" });
	const asked = store.joinAnswersStanding(projection);
	projection.set({ toasts: [] });
	assertEquals(asked(), true);
	store.editJoin(projection, { room: "other" });
	assertEquals(asked(), false);
	const again = store.joinAnswersStanding(projection);
	projection.set({ reaching: { source: "restore", seq: 9 } });
	assertEquals(again(), false);
});

Deno.test("following the same link back keeps what was typed on its card, and another link does not", () => {
	const projection = new PageProjection();
	const link = (room: string) =>
		store.showJoinFor(projection, { source: "link", room: named(room), address: named("") });
	const card = () => {
		const { room, nick } = store.answers(projection);
		return [room.value, nick.value];
	};
	link("garden");
	const untyped = card();
	store.editJoin(projection, { nick: "ada" });
	link("garden");
	assertEquals(card(), ["garden", "ada"]);
	store.editJoin(projection, store.SPENT_JOIN);
	link("garden");
	assertEquals(projection.get().edits.seq === projection.get().reaching.seq, false, "a join that worked is over");
	store.editJoin(projection, { nick: "ada" });
	link("cellar");
	link("garden");
	assertEquals(card(), untyped);
});

Deno.test("a press on a directory keeps the room and nickname typed, and one on a room does not", () => {
	const projection = new PageProjection();
	const press = (address: string, room?: string) =>
		store.showJoinFor(projection, {
			source: "press",
			address: named(address),
			...(room != null && { room: named(room) }),
		});
	const card = () => {
		const { room, address, nick, roomPreset } = store.answers(projection);
		return [room.value, address.value, nick.value, roomPreset.value];
	};
	store.editJoin(projection, { room: "plans", address: "typed.example", nick: "ada", roomPreset: "private" });
	press("other.example");
	assertEquals(card(), ["plans", "other.example", "ada", "private"]);
	press("other.example", "garden");
	assertEquals(card().slice(0, 2), ["garden", "other.example"]);
	assertEquals(card()[2] === "ada", false);
	store.editJoin(projection, store.SPENT_JOIN);
	press("other.example");
	assertEquals(store.answers(projection).nick.from === "edited", false, "a join that worked is over");
});

Deno.test("a refused link is called by the name it was given", () => {
	const page = new RoomsPage();
	const { projection } = page;
	const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
	for (const [label, name] of [["", refusedRoomLink], ["garden", "garden"]]) {
		rememberJoinRefusal(projection, dirId("directory"), link, limited(), {
			destination: { address: link, room: label },
			nick: { kind: "exact", name: "ada" },
		});
		const drawn = drawSidebar(projection);
		assert(drawn.includes(`<span>${name}</span>`), name);
	}
});

Deno.test("a refused join holds a reload until it is answered, unless a name brings it back", () => {
	const projection = new PageProjection();
	const loses = () => reloadLosesWork({ projection, managedSession: null });
	rememberJoinRefusal(projection, "directory", "plans", limited(), null);
	assertEquals(loses(), false, "a room picked by name alone");
	const asked = { policy: privateRoomPolicy() };
	rememberJoinRefusal(projection, "directory", "plans", limited(), asked);
	assertEquals(loses(), true);
	const room = { type: "room", key: "r", dir: dirId("directory"), id: "plans" };
	projection.set({ convs: new Map([["r", room as never]]) });
	assertEquals(loses(), false, "the room is held");
	projection.set({ convs: new Map() });
	dismissRefusedJoin(projection, { directory: "directory", room: "plans" });
	assertEquals(loses(), false);
});
