// Refusals preserve intent and isolate room cooldowns. Expiry schedules nothing.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { createElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../support/assert.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import {
	type ActionRefusal,
	activeRefusal,
	clearRefusal,
	dismissRefusal,
	type JoinTarget,
	remaining,
	rememberRefusal,
} from "../../../web/ui/state/action_refusals.ts";
import {
	dismissRefusedJoin,
	joinLanded,
	joinRefusalKeys,
	keepRefusedJoin,
	rememberJoinRefusal,
} from "../../../web/ui/state/joining/refused_joins.ts";
import { refusalBesideCountdown } from "../../../lib/text/failure.ts";
import { initializeApplication } from "../../support/application.ts";
const { RoomsStore } = await import("../../../web/ui/state/store.ts");
const { supervisionReport } = await import("../../../web/ui/session/supervision_report.ts");
const state = await import("../../../web/ui/state/all.ts");
const { RoomsTab } = await import("../../../web/ui/session/tab.ts");
const { named } = await import("../../../web/ui/state/joining/intent.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const { ActionFeedback, useActionWait } = await import("../../../web/ui/controls/ActionFeedback.tsx");
const { reloadLosesWork } = await import("../../../web/ui/state/view/build_reload.ts");
const { privateRoomPolicy } = await import("../../../web/ui/state/rooms/room_policy.ts");
const { RefusedJoinRow } = await import("../../../web/ui/sidebar/RefusedJoinRow.tsx");
const { JoinFeedback } = await import("../../../web/ui/cards/JoinFeedback.tsx");
const { SessionActsProvider } = await import("../../../web/ui/session/acts.ts");
const { AppActsProvider } = await import("../../../web/ui/state/app_acts.ts");
const { refusedRoomLink } = await import("../../../lib/text/admission.ts");
const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");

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
function Card({ target, answered }: { target: JoinTarget; answered: boolean }) {
	const wait = useActionWait(joinRefusalKeys(target.directory, target.room));
	return createElement(JoinFeedback, { ...wait, target, answered });
}

function draw(store: InstanceType<typeof RoomsStore>, drawn: ReactNode): string {
	// Server rendering reads the fixture state as its initial snapshot.
	store.api.getInitialState = store.api.getState;
	return renderToStaticMarkup(createElement(
		RoomsStoreProvider,
		{ value: store },
		createElement(AppActsProvider, { value: {} as never }, drawn),
	));
}
const drawSidebar = (store: InstanceType<typeof RoomsStore>, onCard: JoinTarget | null = null) =>
	draw(
		store,
		createElement(
			SessionActsProvider,
			{ value: {} as never },
			createElement(RefusedJoinRow, { onCard }),
		),
	);

Deno.test("membership snapshots cannot renew expired advice or clear a newer gesture", () => {
	const descriptor = Object.getOwnPropertyDescriptor(performance, "now");
	let now = 0;
	Object.defineProperty(performance, "now", { configurable: true, value: () => now });
	try {
		const store = new RoomsStore();
		let reports = 0;
		const update = supervisionReport(store, () => reports++);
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
		const original = store.get().actionRefusals.get("join:directory")!;
		assertEquals(original.until, 1000);
		now = 1001;
		update({ failures: [failure] });
		assert(store.get().actionRefusals.get("join:directory") === original, "snapshot renewed expired advice");
		assertEquals(remaining(original), 0);
		rememberJoinRefusal(store, "directory", "room", failure.failure);
		const gesture = store.get().actionRefusals.get("join:directory")!;
		assert(gesture !== original, "new explicit gesture did not acquire its own feedback");
		update({ failures: [failure] });
		update({ failures: [] });
		assert(store.get().actionRefusals.get("join:directory") === gesture, "old report cleared newer feedback");
		now = 2002;
		update({ failures: [failure] });
		assertEquals(store.get().actionRefusals.get("join:directory")?.until, 3002);
		assertEquals(reports, 2, "unchanged reports must not grow the journal");
		update({ failures: [] });
		assertEquals(store.get().actionRefusals.size, 0);
	} finally {
		if (descriptor == null) Reflect.deleteProperty(performance, "now");
		else Object.defineProperty(performance, "now", descriptor);
	}
});
Deno.test("a directory's registration failure is told once each time it stops, and again as it resumes", () => {
	const told: [string, boolean][] = [];
	const update = supervisionReport(new RoomsStore(), () => {}, (id, error) => told.push([id, error != null]));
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
	const store = new RoomsStore();
	const id = dirId("directory");
	state.openDir(store, id, "");
	const update = supervisionReport(store, () => {});
	const failed = {
		failures: [reported({ kind: "discovery", id }, new RoomsError("session-restoration-failed", ""))],
	};
	state.patchDir(store, id, { requestedNick: "ada" });
	update(failed);
	assertEquals(store.get().dirs.get(id)?.session, "connecting", "a nickname's registration says it instead");
	state.patchDir(store, id, { requestedNick: "" });
	update(failed);
	assertEquals(store.get().dirs.get(id)?.session, "disconnected");
});
Deno.test("a dismissed refusal keeps its cooldown, and another try says it again", () => {
	const store = new RoomsStore();
	const wait = limited("room-join");
	rememberJoinRefusal(store, "directory", "room", wait);
	const key = joinRefusalKeys("directory", "room")[1];
	const until = store.get().actionRefusals.get(key)!.until;
	dismissRefusal(store, key);
	const dismissed = store.get().actionRefusals.get(key)!;
	assertEquals([dismissed.dismissed, dismissed.until], [true, until], "the row goes and the wait stays");
	rememberJoinRefusal(store, "directory", "room", wait);
	const again = store.get().actionRefusals.get(key)!;
	assertEquals([again.dismissed, again.until], [undefined, until], "the next try is answered, not extended");
	rememberRefusal(store, "join:other", new RoomsError("admission-busy", ""), { directory: "other", room: "a" });
	dismissRefusal(store, "join:other");
	assertEquals(store.get().actionRefusals.has("join:other"), false, "one with no wait is gone");
});
Deno.test("a wait over a whole directory is said for the room asked for last", () => {
	const store = new RoomsStore();
	const standing = () => store.get().actionRefusals.get("join:directory")!;
	rememberJoinRefusal(store, "directory", "a", limited());
	const first = standing();
	rememberJoinRefusal(store, "directory", "a", limited());
	assert(standing() === first, "the same room asked for again changes nothing");
	rememberJoinRefusal(store, "directory", "b", limited());
	assertEquals([standing().target?.room, standing().until], ["b", first.until], "b is answered, for the time left");
	const asked = standing();
	// A report about another room comes from no gesture, so it moves nothing.
	supervisionReport(store, () => {})({
		failures: [reported({ kind: "directory", id: "directory" }, limited())],
	});
	assert(standing() === asked, "a background report took the wait from the room asked for");
});
Deno.test("a report about another room leaves a standing wait with the room it was said for", () => {
	const store = new RoomsStore();
	const directory = dirId("directory");
	state.openDir(store, directory, "directory");
	const other = state.ensureRoom(store, directory, "b", { persistId: "other" });
	rememberJoinRefusal(store, "directory", "a", limited());
	const asked = store.get().actionRefusals.get("join:directory");
	assertEquals(asked?.target?.room, "a");
	supervisionReport(store, () => {})({
		failures: [reported({ kind: "room", id: "other" }, limited())],
	});
	assert(store.get().actionRefusals.get("join:directory") === asked, "the report took the wait");
	state.forgetConv(store, other.key);
});
Deno.test("a refused join outlasts every report about its directory", () => {
	const store = new RoomsStore();
	const asked = { destination: { room: "a", address: "" }, nick: { kind: "exact", name: "ada" } } as const;
	const kept = () => [...store.get().refusedJoins.values()].map((join) => [join.room, join.asked]);
	rememberJoinRefusal(store, "directory", "a", limited(), asked);
	// Reaching the directory again meets the same wait and names no room.
	rememberJoinRefusal(store, "directory", "", limited());
	assertEquals(store.get().actionRefusals.get("join:directory")?.target?.room, "a");
	clearRefusal(store, "join:directory");
	// The membership worker refuses another room, then stops saying so.
	rememberJoinRefusal(store, "directory", "b", limited());
	clearRefusal(store, "join:directory");
	assertEquals(kept(), [["a", asked]]);
	dismissRefusedJoin(store, { directory: "directory", room: "A" });
	assertEquals(kept(), []);
});
Deno.test("the sidebar offers the last refused join until its room is held", () => {
	const tab = new RoomsTab();
	const { store } = tab;
	const directory = dirId("directory");
	const drawn = (onCard: JoinTarget | null = null) => drawSidebar(store, onCard);
	rememberJoinRefusal(store, directory, "plans", limited(), null);
	assert(drawn().includes("retry-countdown"), "it waits with a countdown");
	// Another room takes the wait, and then the wait goes.
	rememberJoinRefusal(store, directory, "other", limited());
	clearRefusal(store, "join:directory");
	const after = drawn();
	assert(after.includes("plans") && after.includes("Retry join"), "the join is still offered");
	assert(after.includes("rate-limited"), "with why it was refused");
	assertEquals(drawn({ directory, room: "Plans" }), "", "the join card names that room, so it says why");
	const onCard = (answered: boolean) =>
		draw(store, createElement(Card, { target: { directory, room: "Plans" }, answered }));
	assert(onCard(false).includes("rate-limited"), "the card gives the kept reason");
	assertEquals(onCard(true), "", "and not while it tries again");
	assert(drawn({ directory, room: "lobby" }).includes("plans"), "a card asking for another room says nothing of it");
	store.set({ convs: new Map([["r", { type: "room", key: "r", dir: directory, id: "plans" } as never]]) });
	assertEquals(drawn(), "", "a held room says its own standing");
});
Deno.test("a dismissed refusal says nothing once its wait is over", () => {
	const refusal = {
		text: "The directory is busy.",
		failure: new RoomsError("rate-limited", ""),
		target: { directory: "directory", room: "room" },
	};
	const drawn = (entry: Partial<ActionRefusal>) => {
		const store = new RoomsStore();
		store.set({ actionRefusals: new Map([["join", { ...refusal, until: null, ...entry }]]) });
		const Feedback = () => createElement(ActionFeedback, useActionWait("join"));
		return draw(store, createElement(Feedback));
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
		const store = new RoomsStore();
		keepRefusedJoin(store, { directory, room: "a", asked: null, text: "a was refused" });
		const wait = { text, failure: new RoomsError("rate-limited", ""), target: { directory, room: said } };
		store.set({
			actionRefusals: new Map([[joinRefusalKeys(directory, "b")[0], { ...wait, until: null, ...entry }]]),
		});
		return draw(store, createElement(Card, { target: { directory, room }, answered }));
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
	const store = new RoomsStore();
	rememberJoinRefusal(store, "directory", "b", limited());
	const wait = (room: string) => {
		const Wait = () => {
			const { refusal, seconds } = useActionWait(joinRefusalKeys("directory", room), {
				directory: "directory",
				room,
			});
			if (room !== "b") assertEquals(refusal, undefined, "another row adopted the directory countdown");
			return seconds > 0 ? "true" : "false";
		};
		return draw(store, createElement(Wait));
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
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "127.0.0.1:1");
		const room = state.ensureRoom(tab.store, directory, "admission", { persistId: "admission-id" });
		supervisionReport(tab.store, () => {})({
			failures: [reported({ kind: "room", id: "admission-id" }, ROOM_JOIN, reason)],
		});
		const refusal = activeRefusal(tab.store.get().actionRefusals, joinRefusalKeys(room.dir, room.id));
		assertEquals(refusal?.target, { directory: room.dir, room: room.id });
		assertEquals(refusal?.text, refusalBesideCountdown(ROOM_JOIN));
		assert(remaining(refusal) > 0, "the row shows no countdown");
	});
}
Deno.test("room quota preserves draft and does not block another room or directory", () => {
	const store = new RoomsStore();
	const drafts = store.get().drafts;
	const room = new RoomsError("rate-limited", "retry-after-ms=1000; scope=room-join");
	rememberJoinRefusal(store, "directory", "Garden", room);
	const same = activeRefusal(store.get().actionRefusals, joinRefusalKeys("directory", "Garden"));
	assert(remaining(same) > 0, "original room has cooldown");
	assertEquals(activeRefusal(store.get().actionRefusals, joinRefusalKeys("directory", "Other")), undefined);
	assertEquals(
		activeRefusal(store.get().actionRefusals, joinRefusalKeys("other-directory", "Garden")),
		undefined,
	);
	rememberJoinRefusal(store, "directory", "Garden", room);
	assertEquals(
		activeRefusal(store.get().actionRefusals, joinRefusalKeys("directory", "Garden"))?.until,
		same?.until,
	);
	assert(store.get().drafts === drafts, "refusal must preserve exact draft custody");
	assertEquals(remaining(same, same!.until! + 1), 0);
	const aggregate = new RoomsError("rate-limited", "retry-after-ms=2000; scope=join");
	rememberJoinRefusal(store, "directory", "Garden", aggregate);
	assert(
		remaining(activeRefusal(store.get().actionRefusals, joinRefusalKeys("directory", "Other"))) > 0,
		"aggregate applies across rooms",
	);
});
Deno.test("malformed advice cannot create a timer and capacity cannot invent a delay", () => {
	const store = new RoomsStore();
	rememberRefusal(store, "send:one", new RoomsError("rate-limited", "retry-after-ms=999999999; scope=message"));
	assertEquals(remaining(store.get().actionRefusals.get("send:one")), 0);
	clearRefusal(store, "send:one");
	rememberRefusal(store, "send:one", new RoomsError("admission-busy", "accounting full"));
	assertEquals(store.get().actionRefusals.get("send:one")?.until, null);
	assertEquals(rememberRefusal(store, "send:two", new Error("unknown retry-after-ms=1000")), false);
	assertEquals(
		rememberRefusal(store, "send:large", new RoomsError("request-too-large", "scope=message-bytes")),
		true,
	);
	assertEquals(store.get().actionRefusals.get("send:large")?.until, null);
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
	const store = new RoomsStore();
	rememberJoinRefusal(store, "directory", "plans", limited());
	joinLanded(store, "directory", "plans");
	const refusal = activeRefusal(store.get().actionRefusals, joinRefusalKeys("directory", "other"));
	assert(refusal != null && remaining(refusal) > 0, "another room there is still held to the wait");
	assertEquals(store.get().refusedJoins.size, 0);
});

Deno.test("a join's answers stand until the reader types others or arrives another way", () => {
	const store = new RoomsStore();
	state.editJoin(store, { room: "plans", roomPreset: "private" });
	const asked = state.joinAnswersStanding(store);
	store.set({ toasts: [] });
	assertEquals(asked(), true);
	state.editJoin(store, { room: "other" });
	assertEquals(asked(), false);
	const again = state.joinAnswersStanding(store);
	store.set({ reaching: { source: "restore", seq: 9 } });
	assertEquals(again(), false);
});

Deno.test("following the same link back keeps what was typed on its card, and another link does not", () => {
	const store = new RoomsStore();
	const link = (room: string) => state.showJoinFor(store, { source: "link", room: named(room), address: named("") });
	const card = () => {
		const { room, nick } = state.answers(store);
		return [room.value, nick.value];
	};
	link("garden");
	const untyped = card();
	state.editJoin(store, { nick: "ada" });
	link("garden");
	assertEquals(card(), ["garden", "ada"]);
	state.editJoin(store, state.SPENT_JOIN);
	link("garden");
	assertEquals(store.get().edits.seq === store.get().reaching.seq, false, "a join that worked is over");
	state.editJoin(store, { nick: "ada" });
	link("cellar");
	link("garden");
	assertEquals(card(), untyped);
});

Deno.test("a press on a directory keeps the room and nickname typed, and one on a room does not", () => {
	const store = new RoomsStore();
	const press = (address: string, room?: string) =>
		state.showJoinFor(store, {
			source: "press",
			address: named(address),
			...(room != null && { room: named(room) }),
		});
	const card = () => {
		const { room, address, nick, roomPreset } = state.answers(store);
		return [room.value, address.value, nick.value, roomPreset.value];
	};
	state.editJoin(store, { room: "plans", address: "typed.example", nick: "ada", roomPreset: "private" });
	press("other.example");
	assertEquals(card(), ["plans", "other.example", "ada", "private"]);
	press("other.example", "garden");
	assertEquals(card().slice(0, 2), ["garden", "other.example"]);
	assertEquals(card()[2] === "ada", false);
	state.editJoin(store, state.SPENT_JOIN);
	press("other.example");
	assertEquals(state.answers(store).nick.from === "edited", false, "a join that worked is over");
});

Deno.test("a refused link is called by the name it was given", () => {
	const tab = new RoomsTab();
	const { store } = tab;
	const link = "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ";
	for (const [label, name] of [["", refusedRoomLink], ["garden", "garden"]]) {
		rememberJoinRefusal(store, dirId("directory"), link, limited(), {
			destination: { address: link, room: label },
			nick: { kind: "exact", name: "ada" },
		});
		const drawn = drawSidebar(store);
		assert(drawn.includes(`<span>${name}</span>`), name);
	}
});

Deno.test("a refused join holds a reload until it is answered, unless a name brings it back", () => {
	const store = new RoomsStore();
	const loses = () => reloadLosesWork({ store, session: null });
	rememberJoinRefusal(store, "directory", "plans", limited(), null);
	assertEquals(loses(), false, "a room picked by name alone");
	const asked = { policy: privateRoomPolicy() };
	rememberJoinRefusal(store, "directory", "plans", limited(), asked);
	assertEquals(loses(), true);
	const room = { type: "room", key: "r", dir: dirId("directory"), id: "plans" };
	store.set({ convs: new Map([["r", room as never]]) });
	assertEquals(loses(), false, "the room is held");
	store.set({ convs: new Map() });
	dismissRefusedJoin(store, { directory: "directory", room: "plans" });
	assertEquals(loses(), false);
});
