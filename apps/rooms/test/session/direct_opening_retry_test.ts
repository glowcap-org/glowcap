// A direct conversation whose opening ended with an unknown outcome waits for
// the reader. The membership report marks the line, the conversation says
// what happened, and its Reconnect asks the session to retry that one
// membership. The press is busy until the report that answers the retry,
// and settles with its outcome: the line waits again, or the mark goes.
import "../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../assert.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { fixture } from "../support/managed_controller.ts";
import { pressState } from "../support/markup.ts";
import { DIRECT_UNCERTAIN } from "../../lib/failure_data.ts";
import { failureSaid } from "../../lib/text/failure.ts";
import { directReconnectNotYours } from "../../lib/text/conversation.ts";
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
		return Promise.resolve(retried.length);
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
	const report = membershipStatus(f.page.projection, () => {}, session.memberships);
	const turns = async () => {
		for (let turn = 0; turn < 4; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
	};
	try {
		assertEquals(banner(), "", "a live line offers nothing");
		report(uncertain);
		assertEquals(line().openingUncertain, true);
		const shown = banner();
		assert(shown.includes(failureSaid(DIRECT_UNCERTAIN)), shown);
		assertEquals(pressState(shown, "dmReconnect"), "offered", shown);
		press();
		assertEquals(pressState(banner(), "dmReconnect"), "busy", "the press is busy at once");
		await turns();
		assertEquals(retried, ["dm-bob"]);
		// The session taking the retry is not its answer, and neither is a
		// report that answers no retry: one that shows the opening under way,
		// or one that names it again.
		assertEquals(pressState(banner(), "dmReconnect"), "busy");
		report({ failures: [] });
		assertEquals(pressState(banner(), "dmReconnect"), "busy", "an opening under way holds the press");
		report(uncertain);
		assertEquals(pressState(banner(), "dmReconnect"), "busy");
		// The answer that ends unknown again offers the press again.
		report({ ...uncertain, answered: { "dm-bob": retried.length } });
		await turns();
		assertEquals(line().openingUncertain, true);
		assertEquals(pressState(banner(), "dmReconnect"), "offered", "the press ends busy on its answer");
		// A taken retry is answered with the opening under way, so the press
		// goes with no moment offered, until a report names the line again.
		press();
		await turns();
		assertEquals(retried, ["dm-bob", "dm-bob"]);
		report({ failures: [], answered: { "dm-bob": retried.length } });
		assertEquals(line().openingUncertain, undefined);
		await turns();
		assertEquals(banner(), "", "the answer retires the press");
		assertEquals(line().reconnectAttempt, undefined);
		report(uncertain);
		assertEquals(pressState(banner(), "dmReconnect"), "offered");
		// A reader whose link cannot act in the session is offered no press, and
		// the words say what that reader can do instead.
		f.page.projection.set({ managedAccess: { status: "active", effective: { permissions: [] } } });
		const watching = banner();
		assert(!watching.includes('id="dmReconnect"'), watching);
		assert(watching.includes(directReconnectNotYours.replaceAll("'", "&#x27;")), watching);
		assert(!watching.includes(failureSaid(DIRECT_UNCERTAIN)), watching);
		// A closed line whose person is reachable again tells that reader who
		// can reconnect it too.
		report({ failures: [] });
		store.put(f.page.projection, { ...line(), line: "closed" });
		store.setDmable(f.page.projection, f.id, "bob", "registration", true);
		const closed = banner();
		assert(!closed.includes('id="dmReconnect"'), closed);
		assert(closed.includes(directReconnectNotYours.replaceAll("'", "&#x27;")), closed);
		f.page.projection.set({
			managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } },
		});
		assertEquals(pressState(banner(), "dmReconnect"), "offered", "a reader who can act is offered the press");
	} finally {
		f.close();
	}
});
