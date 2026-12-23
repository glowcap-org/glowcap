// The page-notice stack: several may be up, dismissing one leaves the others
// in order, and a looping failure cannot grow it without bound. An operations
// capability that stops answering says so here too, which is the one way one
// of them ends that the reader neither asked for nor can see coming. The
// server ask an act raises on a page with no Rooms server is held here too.

/// <reference lib="dom" />

import "./support/match_media.ts";
import { assert, assertEquals } from "./assert.ts";
import { fail } from "./support/fail.ts";
const store = await import("../web/ui/store.ts");
const projection = new store.PageProjection();
const { NoticeStay, toastTime } = await import("../web/ui/toast.ts");
const { serverAskFor, serverNeedAddress } = await import("../lib/text/session.ts");

function clearToasts(): void {
	for (const notice of [...projection.get().toasts]) store.dismissToast(projection, notice.id);
}

Deno.test("toasts stack, and dismissing one leaves the others in order", () => {
	clearToasts();
	store.toast(projection, "success", "Room created");
	store.toast(projection, "failure", "Would not copy");
	store.toast(projection, "warning", "Look at this");
	const stacked = projection.get().toasts;
	assertEquals(stacked.map((notice) => [notice.kind, notice.text]), [
		["warning", "Look at this"],
		["failure", "Would not copy"],
		["success", "Room created"],
	], "three notices stand with the newest on top");
	store.dismissToast(projection, stacked[1].id);
	assertEquals(projection.get().toasts.map((notice) => notice.text), [
		"Look at this",
		"Room created",
	], "the gap closes rather than leaving a hole");
	clearToasts();
});

Deno.test("a looping failure cannot bury the page in notices", () => {
	clearToasts();
	for (let n = 0; n < 8; n++) store.toast(projection, "failure", "again " + n);
	const left = projection.get().toasts;
	assertEquals(left.length, 5, "the stack is capped");
	assertEquals(left[0].text, "again 7", "the newest remain on top");
	assertEquals(left[4].text, "again 3", "the oldest above the cap were dropped");
	clearToasts();
});

Deno.test("a stack full of failures takes no success, and still takes a failure", () => {
	clearToasts();
	for (let n = 0; n < 5; n++) store.toast(projection, "failure", "broke " + n);
	const standing = projection.get().toasts;
	store.toast(projection, "success", "Room created");
	assertEquals(projection.get().toasts, standing);
	store.toast(projection, "warning", "slow");
	assertEquals(projection.get().toasts.map((one) => one.text), ["slow", "broke 4", "broke 3", "broke 2", "broke 1"]);
	clearToasts();
});

Deno.test("a full stack gives up a success before a failure nobody has read", () => {
	clearToasts();
	store.toast(projection, "failure", "Would not copy");
	for (let n = 0; n < 6; n++) store.toast(projection, "success", "done " + n);
	assertEquals(projection.get().toasts.map((notice) => notice.text), [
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
	store.toast(projection, "failure", "Would not copy");
	const first = projection.get().toasts[0].id;
	store.toast(projection, "success", "Room created");
	store.toast(projection, "failure", "Would not copy");
	const standing = projection.get().toasts;
	assertEquals(standing.map((notice) => notice.text), ["Room created", "Would not copy"]);
	assertEquals(standing[1].id, first, "a reader on it keeps their place");
	assert(standing[1].raised > standing[0].raised, "and it is read out and timed again");
	for (let n = 0; n < 4; n++) store.toast(projection, "failure", "again " + n);
	assertEquals(
		projection.get().toasts.map((notice) => notice.text),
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
	store.toast(projection, "success", "Room created");
	const id = projection.get().toasts[0].id;
	store.dismissToast(projection, id);
	store.dismissToast(projection, id);
	assertEquals(projection.get().toasts.length, 0);
});

Deno.test("an act that needs a Rooms server holds where it resumes until the ask is answered", () => {
	store.askServer(projection, "/join#room=general", "This address needs one.");
	assertEquals(
		projection.get().serverAsk,
		{ resume: "/join#room=general", lead: "This address needs one." },
		"the ask names where to resume and what for",
	);
	store.askServer(projection, null, "Its relay did not answer.");
	assertEquals(
		projection.get().serverAsk,
		{ resume: null, lead: "Its relay did not answer." },
		"a later ask replaces the first",
	);
	store.dismissServerAsk(projection);
	assertEquals(projection.get().serverAsk, null, "dismissing takes the ask down");
	store.dismissServerAsk(projection);
	assertEquals(projection.get().serverAsk, null, "dismissing an ask that is gone is nothing");
});

Deno.test("an act that reaches through a Rooms server is gated on one before it does anything", () => {
	projection.set({ server: null, serverAsk: null });
	assertEquals(
		store.serverOrAsk(projection, serverAskFor(serverNeedAddress), () => "/join#room=general"),
		null,
		"with no server the act waits",
	);
	assertEquals(
		projection.get().serverAsk,
		{ resume: "/join#room=general", lead: serverAskFor(serverNeedAddress) },
		"and the page asks with the act's own lead, naming where to resume",
	);
	store.dismissServerAsk(projection);
	const held = { base: "https://rooms.example/", chosen: true, directory: null };
	projection.set({ server: held });
	assertEquals(
		store.serverOrAsk(projection, serverAskFor(serverNeedAddress), () => {
			throw new Error("the resume address is not read while a server is held");
		}),
		held,
		"with a server the act goes, through that server",
	);
	assertEquals(projection.get().serverAsk, null, "and nothing is asked");
	projection.set({ server: null });
});
