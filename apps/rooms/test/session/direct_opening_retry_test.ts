// A direct conversation whose opening ended with an unknown outcome waits for
// the reader. The membership report marks the line, the conversation says
// what happened, and its Reconnect asks the session to retry that one
// membership. Once the report no longer names it, the mark goes.
// An invitation opens the room it becomes, as every other press that opens a
// conversation does.
import "../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../assert.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { fixture } from "../support/managed_controller.ts";
import { pressState } from "../support/markup.ts";
import { DIRECT_UNCERTAIN } from "../../lib/failure_data.ts";
import { failureSaid, failureSummary } from "../../lib/text/failure.ts";
import { directReconnect } from "../../lib/text/direct_reconnect.ts";
import { membershipStatus } from "../../web/ui/session/managed/membership_status.ts";
import { DirectReconnectView } from "../../web/ui/panes/DirectReconnect.tsx";
import { useDirectAttempt } from "../../web/ui/panes/DirectReconnectPlaces.tsx";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import * as store from "../../web/ui/store.ts";

const reason = "the membership admission's outcome is unknown";
const uncertain = {
	failures: [{
		target: { kind: "direct", id: "dm-bob" },
		reason,
		failure: { status: -12, reason, code: DIRECT_UNCERTAIN, detail: reason },
	}],
};

Deno.test("an unknown direct opening says so and its Reconnect retries that membership", async () => {
	const f = fixture();
	const session = f.page.managedSession;
	assert(session != null, "the page shows its session");
	const retried: string[] = [];
	session.actions.retryMembership = (id) => {
		retried.push(id);
		return Promise.resolve();
	};
	store.openDir(f.page.projection, f.id, f.route);
	const opened = store.restoreDm(f.page.projection, f.id, "bob", "registration", "dm-bob", true);
	assert(opened != null, "the direct conversation is shown");
	store.put(f.page.projection, { ...opened, line: "live" });
	f.page.projection.set({ managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	f.page.projection.api.getInitialState = f.page.projection.api.getState;
	const line = () => {
		const conv = store.getConv(f.page.projection, opened.key);
		assert(conv?.type === "dm", "the direct conversation stays shown");
		return conv;
	};
	// The banner over the page's own attempt, with its press held where the
	// test reads it.
	let press = () => {};
	function Banner() {
		const conv = line();
		const attempt = useDirectAttempt(conv);
		press = attempt.reconnect;
		return DirectReconnectView({ conv, attempt });
	}
	const banner = () =>
		renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: f.page.projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({}) },
					h(RoomsSessionProvider, { value: f.controller }, h(Banner)),
				),
			),
		);
	const report = membershipStatus(f.page.projection, () => {});
	try {
		assertEquals(banner(), "", "a live line offers nothing");
		report(uncertain);
		assertEquals(line().openingUncertain, true);
		const shown = banner();
		assert(shown.includes(failureSaid(DIRECT_UNCERTAIN)), shown);
		assertEquals(pressState(shown, "dmReconnect"), "offered", shown);
		press();
		// The press settles within this turn's microtasks.
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(retried, ["dm-bob"]);
		// The accepted retry holds the press busy until the report changes, so
		// a second press sends nothing.
		assertEquals(pressState(banner(), "dmReconnect"), "busy");
		press();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(retried, ["dm-bob"]);
		// The retry under way leaves the report, and the line with it.
		report({ failures: [] });
		assertEquals(line().openingUncertain, undefined);
		assertEquals(line().reconnectAttempt, undefined);
		assertEquals(banner(), "");
		// A retry that ends unknown again offers the press again.
		report(uncertain);
		assertEquals(pressState(banner(), "dmReconnect"), "offered");
		// A viewer who may not reconnect reads what happened and no step to take.
		f.page.projection.set({ managedAccess: { status: "active", effective: { permissions: [] } } });
		const watched = banner();
		assert(watched.includes(failureSummary(DIRECT_UNCERTAIN)) && !watched.includes(directReconnect), watched);
	} finally {
		f.close();
	}
});

Deno.test("an invitation shows its room unless the reader typed or went elsewhere meanwhile", async () => {
	for (const meanwhile of ["waited", "typed", "went elsewhere"] as const) {
		const f = fixture();
		const { openings, actions } = f.page.managedSession!;
		const taken = Promise.withResolvers<string>();
		actions.acceptInvitation = () => taken.promise;
		openings.keepsPage = () => () => meanwhile === "typed";
		try {
			const press = f.controller.acceptInvite("one");
			if (meanwhile === "went elsewhere") openings.dismiss();
			taken.resolve("room");
			assertEquals(await press, "", meanwhile);
			await openings.close();
			assertEquals(f.calls, meanwhile === "waited" ? [["select", ["room"]]] : [], meanwhile);
		} finally {
			f.close();
		}
	}
});
