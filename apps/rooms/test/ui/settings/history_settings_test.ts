// Reading saved messages and changing recording policy require different access.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "@std/assert";
import { fixture } from "../../support/session_acts.ts";
import { viewer } from "../../support/viewer.ts";
import { HistorySettings, standingReply } from "../../../web/ui/settings/History.tsx";
import { SessionSettings } from "../../../web/ui/settings/Session.tsx";
import { SessionActsProvider } from "../../../web/ui/session/acts.ts";
import { AppActsProvider } from "../../../web/ui/state/app_acts.ts";
import { createAppActs } from "../../../web/ui/app/create_app_acts.ts";
import { RoomsStoreProvider } from "../../../web/ui/state/use_state.ts";
import { SessionProvider } from "../../../web/ui/session/context.tsx";
import { ModalProvider } from "../../../web/ui/behavior/modal.ts";
import { CommitmentProvider } from "../../../web/ui/behavior/commitment.tsx";
import { UnsavedForms } from "../../../web/ui/state/view/unsaved_forms.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { historyKeptByPeer } from "../../../lib/text/session_settings.ts";
import { historyReadAgain, historyTitle, sessionSettingsLocation } from "../../../lib/text/session_places.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";

for (
	const status of [
		"idle",
		"connecting",
		"connected",
		"unavailable",
	] satisfies import("../../../web/ui/state/chat/archive_model.ts").ArchiveTargetView["status"][]
) {
	Deno.test(`history retry is offered only for failed reads: ${status}`, () => {
		const f = fixture();
		try {
			const html = renderToStaticMarkup(h(
				RoomsStoreProvider,
				{ value: f.tab.store },
				h(
					SessionActsProvider,
					{ value: f.acts },
					h(
						ModalProvider,
						null,
						h(HistorySettings, {
							canConfigure: false,
							canRead: true,
							keepHistory: false,
							archiveTarget: { kind: "owned", status, error: "" },
						}),
					),
				),
			));
			assertEquals(html.includes("historyReadAgain"), status === "unavailable");
			assert(!html.includes("keepHistoryToggle"));
		} finally {
			f.close();
		}
	});
}

Deno.test("an attached reader can retry saved history without changing recording", async () => {
	const f = fixture();
	const session = viewer({});
	f.tab.openSession.set({ kind: "attached", sturdyref: "session-link" });
	f.tab.store.set({
		access: { status: "active", effective: { permissions: ["history"] } },
		keepHistory: false,
		archiveTarget: { kind: "owned", status: "unavailable", error: "offline" },
	});
	// Server rendering reads the fixture state as its initial snapshot.
	f.tab.store.api.getInitialState = f.tab.store.api.getState;
	const app = createAppActs(
		f.tab,
		() => {},
		() => "/",
		() => Promise.resolve({ session, local: false }),
	);
	try {
		const html = renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: f.tab.store },
				h(
					AppActsProvider,
					{ value: app },
					h(
						SessionActsProvider,
						{ value: f.acts },
						h(
							SessionProvider,
							{ value: session },
							h(
								ModalProvider,
								null,
								h(
									CommitmentProvider,
									{ unsavedForms: new UnsavedForms() },
									h(SessionSettings),
								),
							),
						),
					),
				),
			),
		);
		assert(html.includes("historyReadAgain"), "read-only attached access needs the recovery action");
		assert(html.includes("offline"), "the retry control must show the read failure that made it available");
		assert(!html.includes("keepHistoryToggle"), "read access cannot change shared recording policy");
		assert(!html.includes("archivePeerOpen"), "read access cannot choose where messages are kept");
	} finally {
		f.close();
		await session.close();
	}
});

Deno.test("history refusals name the available action and its Settings location", () => {
	for (
		const key of [
			"archive-invalid",
			"history-unavailable",
		] satisfies import("../../../lib/text/local_refusals.ts").LocalRefusalKey[]
	) {
		const said = refusalText(new LocalRefusal(key));
		assert(said.includes(historyReadAgain));
		assert(said.includes(sessionSettingsLocation));
	}
});

Deno.test("an archive this access may not read shows its reason and offers no retry", () => {
	const f = fixture();
	try {
		const html = renderToStaticMarkup(h(
			RoomsStoreProvider,
			{ value: f.tab.store },
			h(
				SessionActsProvider,
				{ value: f.acts },
				h(
					AppActsProvider,
					{ value: {} as never },
					h(
						ModalProvider,
						null,
						h(HistorySettings, {
							canConfigure: false,
							canRead: true,
							keepHistory: true,
							archiveTarget: {
								kind: "peer",
								status: "denied",
								error: "not permitted here",
							},
						}),
					),
				),
			),
		));
		assert(html.includes("not permitted here"));
		assert(!html.includes("is unavailable"), "a peer this access may not read is not reported as unreachable");
		assert(html.includes(historyKeptByPeer), "the reader is told who keeps the messages");
		assert(!html.includes("historyReadAgain"), "a retry cannot change what this access permits");
	} finally {
		f.close();
	}
});

Deno.test("the archive-unavailable notice names the retry control and where it is", () => {
	const said = sessionNotices.archiveUnavailable;
	assert(said.includes(historyReadAgain));
	assert(said.includes(historyTitle));
	assert(said.includes(sessionSettingsLocation));
});

Deno.test("a retry's reply leaves the card once a later read changes the status", () => {
	assertEquals(standingReply("choose the retry", "unavailable", "unavailable"), "choose the retry");
	assertEquals(
		standingReply("choose the retry", "unavailable", "connected"),
		"",
		"the retry control is gone, so its advice goes too",
	);
});
