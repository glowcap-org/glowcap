// A direct conversation whose opening ended with an unknown outcome waits for
// the reader. The membership report marks the line, the conversation says
// what happened, and its Reconnect asks the session to retry that one
// membership. Once the report no longer names it, the mark goes.
// An invitation opens the room it becomes, as every other press that opens a
// conversation does.
import "../../../support/match_media.ts";
import { createElement as h, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { fixture } from "../../../support/session_acts.ts";
import { pressState } from "../../../support/markup.ts";
import { DIRECT_UNCERTAIN } from "../../../../lib/generated/failure_codes.ts";
import { failureSaid } from "../../../../lib/text/failure.ts";
import { directReconnect } from "../../../../lib/text/direct_reconnect.ts";
import { supervisionReport } from "../../../../web/ui/session/supervision_report.ts";
import { useComposerReconnect } from "../../../../web/ui/chat/composer/ComposerReconnect.tsx";
import { SessionActsProvider } from "../../../../web/ui/session/acts.ts";
import { RoomsStoreProvider } from "../../../../web/ui/state/use_state.ts";
import { WritingProvider } from "../../../../web/ui/chat/writing.tsx";
import { AppActsProvider } from "../../../../web/ui/state/app_acts.ts";
import type { AppActs } from "../../../../web/ui/state/app_acts.ts";
import * as state from "../../../../web/ui/state/all.ts";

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
	const session = f.tab.session;
	assert(session != null, "the page shows its session");
	const retried: string[] = [];
	session.requests.retryMembership = (id) => {
		retried.push(id);
		return Promise.resolve();
	};
	state.openDir(f.tab.store, f.id, f.route);
	const opened = state.restoreDm(f.tab.store, f.id, "bob", "registration", "dm-bob", true);
	assert(opened != null, "the direct conversation is shown");
	state.put(f.tab.store, { ...opened, line: { state: "live" } });
	f.tab.store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	f.tab.store.api.getInitialState = f.tab.store.api.getState;
	const line = () => {
		const conv = state.getConv(f.tab.store, opened.key);
		assert(conv?.type === "dm", "the direct conversation stays shown");
		return conv;
	};
	// The composer's send slot, with its press held where the test reads it.
	let press = () => {};
	function Slot() {
		const slot: { press: ReactNode } = useComposerReconnect(line(), { current: null });
		if (isValidElement<{ onPress: () => void }>(slot.press)) press = slot.press.props.onPress;
		return slot.press;
	}
	const drawn = () =>
		renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: f.tab.store },
				h(
					AppActsProvider,
					{ value: fakeHandle<AppActs>({}) },
					h(SessionActsProvider, { value: f.acts }, h(WritingProvider, { conv: line() }, h(Slot))),
				),
			),
		);
	const report = supervisionReport(f.tab.store, () => {});
	try {
		assertEquals(drawn(), "", "a live line offers nothing");
		report(uncertain);
		assertEquals(line().line.state, "uncertain");
		const shown = drawn();
		assert(failureSaid(DIRECT_UNCERTAIN).includes(directReconnect), "the failure names the press");
		assertEquals(pressState(shown, "dmReconnect"), "offered", shown);
		press();
		// The press settles within this turn's microtasks.
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(retried, ["dm-bob"]);
		// The accepted retry holds the press busy until the report changes, so
		// a second press sends nothing.
		assertEquals(pressState(drawn(), "dmReconnect"), "busy");
		press();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(retried, ["dm-bob"]);
		// The retry under way leaves the report, and the line with it.
		report({ failures: [] });
		assertEquals(line().line, { state: "live" });
		assertEquals(drawn(), "");
		// A retry that ends unknown again offers the press again.
		report(uncertain);
		assertEquals(pressState(drawn(), "dmReconnect"), "offered");
		// A viewer who may not reconnect is offered no press.
		f.tab.store.set({ access: { status: "active", effective: { permissions: [] } } });
		assertEquals(drawn(), "");
	} finally {
		f.close();
	}
});

Deno.test("an invitation shows its room unless the reader typed or went elsewhere meanwhile", async () => {
	for (const meanwhile of ["waited", "typed", "went elsewhere"] as const) {
		const f = fixture();
		const { openings, requests } = f.tab.session!;
		const taken = Promise.withResolvers<string>();
		requests.acceptInvitation = () => taken.promise;
		openings.keepsPage = () => () => meanwhile === "typed";
		try {
			const press = f.acts.acceptInvite("one");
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
