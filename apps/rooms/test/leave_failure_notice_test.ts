// A failed leave is told in its own bar, worded for what it leaves and
// whether its row changed or went, with the directory named when another
// room shown has the same name. A leave the session still tries says so and
// offers a retry, with no dismissal. A leave refused for good says what may
// stay and offers only Dismiss. Several removed rooms of one directory share
// one line and one retry. A viewer who cannot change the workspace is told
// who can, and a leave the session's answers show waiting is busy on every
// page.
import "./support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "@std/assert";
import { fakeHandle } from "./support/managed_link.ts";
import { pressState } from "./support/markup.ts";
import { PageProjection } from "../web/ui/store/projection.ts";
import type { LeaveFailure } from "../web/ui/store/projection.ts";
import { dirId } from "../web/ui/directory.ts";
import { ensureRoom } from "../web/ui/store/convs.ts";
import { directoryName } from "../web/ui/text.ts";
import type { RoomsSessionController } from "../web/ui/controller/session.ts";
import { RoomsSessionProvider } from "../web/ui/controller/session.ts";
import { RoomsProjectionProvider } from "../web/ui/hooks.ts";
import { LeaveFailureNotice } from "../web/ui/panes/LeaveFailureNotice.tsx";
import {
	earlierLeaveRetry,
	earlierMembershipHeld,
	leaveDismiss,
	leaveFailed,
	leaveFailedRooms,
	leaveKeepsTrying,
	leaveKept,
	leaveNotYours,
	leaveRetry,
} from "../lib/text/conversation.ts";

const why = "the room no longer answers";

function shown(leaves: Record<string, LeaveFailure>, permitted = true, busy: string[] = []) {
	const projection = new PageProjection();
	projection.set({
		leaveFailures: new Map(Object.entries(leaves)),
		leaveBusy: new Set(busy),
		managedAccess: { status: "active", effective: { permissions: permitted ? ["interactWorkspace"] : [] } },
	});
	return { projection, markup: () => render(projection) };
}

function render(projection: PageProjection): string {
	// The server render reads the store's initial state, so it reads now.
	projection.api.getInitialState = projection.api.getState;
	const controller = fakeHandle<RoomsSessionController>({
		retryLeave: () => Promise.resolve(""),
		dismissLeave: () => Promise.resolve(""),
	});
	return renderToStaticMarkup(
		h(
			RoomsProjectionProvider,
			{ value: projection },
			h(RoomsSessionProvider, { value: controller }, h(LeaveFailureNotice)),
		),
	);
}

/** `text` as the markup escapes it. */
function escaped(text: string): string {
	return text.replaceAll("'", "&#x27;");
}

/** A removed room's leave in directory `dir`. */
function removed(name: string, directory = "dir", final = false): LeaveFailure {
	return { of: "room", directory, name, retired: "removed", final, why };
}

Deno.test("a removed room's failed leave says the session keeps trying, with a retry and no dismissal", () => {
	const markup = shown({ gone: removed("kitchen") }).markup();
	assert(markup.includes(escaped(leaveFailed({ of: "room", name: "kitchen", on: null }))), markup);
	assert(markup.includes(why), markup);
	assert(markup.includes(leaveKeepsTrying), markup);
	assert(markup.includes(leaveRetry), markup);
	assertEquals(pressState(markup, "leaveRetry-gone"), "offered");
	assert(!markup.includes(leaveDismiss), markup);
});

Deno.test("a leave refused for good says what may stay, and is dismissed, not retried", () => {
	const markup = shown({ gone: removed("kitchen", "dir", true) }).markup();
	assert(markup.includes(escaped(leaveKept({ of: "room", name: "kitchen", on: null }))), markup);
	assert(!markup.includes(leaveKeepsTrying), markup);
	assert(!markup.includes('id="leaveRetry-gone"'), markup);
	assertEquals(pressState(markup, "leaveDismiss-gone"), "offered");
});

Deno.test("a changed room whose earlier seat stands asks to leave it again", () => {
	const page = shown({
		changed: { of: "room", directory: "dir", name: "kitchen", retired: "changed", final: false, why },
	});
	const markup = page.markup();
	assert(markup.includes(escaped(earlierMembershipHeld({ of: "room", name: "kitchen", on: null }))), markup);
	assert(markup.includes(escaped(earlierLeaveRetry)), markup);
	assert(!markup.includes(leaveDismiss), markup);
});

Deno.test("a shared room name names its directory, and a directory or person names itself", () => {
	const page = shown({
		gone: removed("kitchen"),
		person: { of: "direct", directory: "dir", name: "ada", retired: "removed", final: false, why },
		place: { of: "directory", directory: "other", name: "", retired: "removed", final: false, why },
	});
	ensureRoom(page.projection, dirId("elsewhere"), "Kitchen");
	const markup = page.markup();
	const home = page.projection.get().homeDirectory;
	const on = directoryName(dirId("dir"), home);
	assert(markup.includes(escaped(leaveFailed({ of: "room", name: "kitchen", on }))), markup);
	assert(markup.includes(escaped(leaveFailed({ of: "direct", name: "ada" }))), markup);
	const other = directoryName(dirId("other"), home);
	assert(markup.includes(escaped(leaveFailed({ of: "directory", directory: other }))), markup);
});

Deno.test("several removed rooms of one directory share one line and one retry", () => {
	const page = shown({
		a: removed("attic"),
		b: removed("bakery"),
		c: removed("cellar"),
		lone: removed("lobby", "other"),
		kept: removed("kiln", "dir", true),
	});
	const markup = page.markup();
	const dir = directoryName(dirId("dir"), page.projection.get().homeDirectory);
	assert(markup.includes(escaped(leaveFailedRooms(dir, ["attic", "bakery", "cellar"]))), markup);
	assertEquals(pressState(markup, "leaveRetry-a"), "offered");
	assert(!markup.includes('id="leaveRetry-b"') && !markup.includes('id="leaveRetry-c"'), markup);
	// A single failed leave elsewhere keeps its own line, and so does one
	// refused for good, which is dismissed on its own.
	assert(markup.includes(escaped(leaveFailed({ of: "room", name: "lobby", on: null }))), markup);
	assertEquals(pressState(markup, "leaveRetry-lone"), "offered");
	assertEquals(pressState(markup, "leaveDismiss-kept"), "offered");
	// The shared line is busy while any of its leaves waits on an act.
	page.projection.set({ leaveBusy: new Set(["b"]) });
	assertEquals(pressState(page.markup(), "leaveRetry-a"), "busy");
});

Deno.test("a viewer who cannot change the workspace is told who can, with no press", () => {
	const markup = shown({ gone: removed("kitchen"), kept: removed("kiln", "dir", true) }, false).markup();
	assert(markup.includes(escaped(leaveFailed({ of: "room", name: "kitchen", on: null }))), markup);
	assert(markup.includes(escaped(leaveNotYours(false))), markup);
	assert(markup.includes(escaped(leaveNotYours(true))), markup);
	assert(!markup.includes('id="leaveRetry-gone"'), markup);
	assert(!markup.includes('id="leaveDismiss-kept"'), markup);
});

Deno.test("a leave the session has not answered is busy", () => {
	const markup = shown({ gone: removed("kitchen"), kept: removed("kiln", "dir", true) }, true, ["gone", "kept"])
		.markup();
	assertEquals(pressState(markup, "leaveRetry-gone"), "busy");
	assertEquals(pressState(markup, "leaveDismiss-kept"), "busy");
});

Deno.test("a row's busy act leaves a leave of the same id offered", () => {
	const page = shown({ gone: removed("kitchen") });
	page.projection.set({ membershipBusy: new Set(["gone"]) });
	assertEquals(pressState(page.markup(), "leaveRetry-gone"), "offered");
});
