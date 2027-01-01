// The page-notice stack: several may be up, dismissing one leaves the others
// in order, and a looping failure cannot grow it without bound. An operations
// capability that stops answering says so here too, which is the one way one
// of them ends that the reader neither asked for nor can see coming. The
// server ask an act raises on a page with no Rooms server is held here too.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fail } from "../../../support/fail.ts";
const state = await import("../../../../web/ui/state/all.ts");
const store = new state.RoomsStore();
const { NoticeStay, toastTime } = await import("../../../../web/ui/state/view/toast.ts");
const { serverAskFor, serverNeedAddress } = await import("../../../../lib/text/session.ts");

function clearToasts(): void {
	for (const notice of [...store.get().toasts]) state.dismissToast(store, notice.id);
}

Deno.test("toasts stack, and dismissing one leaves the others in order", () => {
	clearToasts();
	state.toast(store, "success", "Room created");
	state.toast(store, "failure", "Would not copy");
	state.toast(store, "warning", "Look at this");
	const stacked = store.get().toasts;
	assertEquals(stacked.map((notice) => [notice.kind, notice.text]), [
		["warning", "Look at this"],
		["failure", "Would not copy"],
		["success", "Room created"],
	], "three notices stand with the newest on top");
	state.dismissToast(store, stacked[1].id);
	assertEquals(store.get().toasts.map((notice) => notice.text), [
		"Look at this",
		"Room created",
	], "the gap closes rather than leaving a hole");
	clearToasts();
});

Deno.test("a looping failure cannot bury the page in notices", () => {
	clearToasts();
	for (let n = 0; n < 8; n++) state.toast(store, "failure", "again " + n);
	const left = store.get().toasts;
	assertEquals(left.length, 5, "the stack is capped");
	assertEquals(left[0].text, "again 7", "the newest remain on top");
	assertEquals(left[4].text, "again 3", "the oldest above the cap were dropped");
	clearToasts();
});

Deno.test("a stack full of failures takes no success, and still takes a failure", () => {
	clearToasts();
	for (let n = 0; n < 5; n++) state.toast(store, "failure", "broke " + n);
	const standing = store.get().toasts;
	state.toast(store, "success", "Room created");
	assertEquals(store.get().toasts, standing);
	state.toast(store, "warning", "slow");
	assertEquals(store.get().toasts.map((one) => one.text), ["slow", "broke 4", "broke 3", "broke 2", "broke 1"]);
	clearToasts();
});

Deno.test("a full stack gives up a success before a failure nobody has read", () => {
	clearToasts();
	state.toast(store, "failure", "Would not copy");
	for (let n = 0; n < 6; n++) state.toast(store, "success", "done " + n);
	assertEquals(store.get().toasts.map((notice) => notice.text), [
		"done 5",
		"done 4",
		"done 3",
		"done 2",
		"Would not copy",
	]);
	clearToasts();
});

Deno.test("a repeated notice is raised again where it stands", () => {
	clearToasts();
	state.toast(store, "failure", "Would not copy");
	const first = store.get().toasts[0].id;
	state.toast(store, "success", "Room created");
	state.toast(store, "failure", "Would not copy");
	const standing = store.get().toasts;
	assertEquals(standing.map((notice) => notice.text), ["Room created", "Would not copy"]);
	assertEquals(standing[1].id, first, "a reader on it keeps their place");
	assert(standing[1].raised > standing[0].raised, "and it is read out and timed again");
	for (let n = 0; n < 4; n++) state.toast(store, "failure", "again " + n);
	assertEquals(
		store.get().toasts.map((notice) => notice.text),
		["again 3", "again 2", "again 1", "again 0", "Would not copy"],
		"a full stack drops the one raised longest ago, not the one just repeated",
	);
	clearToasts();
});

Deno.test("a notice stands long enough for its kind and its length", () => {
	assertEquals(toastTime("success", "Room created"), 4000);
	assertEquals(toastTime("failure", "Would not copy"), 7000, "news outlasts a confirmation");
	assertEquals(toastTime("success", "x".repeat(100)), 7500, "a longer text gets its reading time");
	assertEquals(toastTime("failure", "x".repeat(5000)), 12_000, "a folded text does not stand forever");
});

Deno.test("a held notice stays until the last hold on it ends", async () => {
	const left = Promise.withResolvers<void>();
	let gone = false;
	const stay = new NoticeStay(5, () => {
		gone = true;
		left.resolve();
	}, ["hidden"]);
	const past = () => new Promise((resolve) => setTimeout(resolve, 20));
	await past();
	stay.hold("focus");
	stay.resume("hidden");
	await past();
	assertEquals(gone, false, "raised behind another tab, then held by the keyboard");
	stay.resume("focus");
	await left.promise;
	new NoticeStay(5, () => fail("a stopped notice left")).stop();
	await past();
});

Deno.test("dismissing a notice that is already gone is nothing", () => {
	clearToasts();
	state.toast(store, "success", "Room created");
	const id = store.get().toasts[0].id;
	state.dismissToast(store, id);
	state.dismissToast(store, id);
	assertEquals(store.get().toasts.length, 0);
});

Deno.test("an act that needs a Rooms server holds where it resumes until the ask is answered", () => {
	state.askServer(store, "/join#room=general", "This address needs one.");
	assertEquals(
		store.get().serverAsk,
		{ resume: "/join#room=general", lead: "This address needs one." },
		"the ask names where to resume and what for",
	);
	state.askServer(store, null, "Its relay did not answer.");
	assertEquals(
		store.get().serverAsk,
		{ resume: null, lead: "Its relay did not answer." },
		"a later ask replaces the first",
	);
	state.dismissServerAsk(store);
	assertEquals(store.get().serverAsk, null, "dismissing takes the ask down");
	state.dismissServerAsk(store);
	assertEquals(store.get().serverAsk, null, "dismissing an ask that is gone is nothing");
});

Deno.test("an act that reaches through a Rooms server is gated on one before it does anything", () => {
	store.set({ server: null, serverAsk: null });
	assertEquals(
		state.serverOrAsk(store, serverAskFor(serverNeedAddress), () => "/join#room=general"),
		null,
		"with no server the act waits",
	);
	assertEquals(
		store.get().serverAsk,
		{ resume: "/join#room=general", lead: serverAskFor(serverNeedAddress) },
		"and the page asks with the act's own lead, naming where to resume",
	);
	state.dismissServerAsk(store);
	const held = { base: "https://rooms.example/", chosen: true, directory: null };
	store.set({ server: held });
	assertEquals(
		state.serverOrAsk(store, serverAskFor(serverNeedAddress), () => {
			throw new Error("the resume address is not read while a server is held");
		}),
		held,
		"with a server the act goes, through that server",
	);
	assertEquals(store.get().serverAsk, null, "and nothing is asked");
	store.set({ server: null });
});
