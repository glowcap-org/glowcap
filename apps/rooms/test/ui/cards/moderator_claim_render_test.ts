// The Issue moderator link button asks only the held room manager. Joined
// membership is not part of that operation, so the button stays offered while a
// room reconnects. This is render eligibility only: it proves neither an
// in-flight busy state nor a click. The controller and Rust proofs cover issuance.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { MemoryRouter } from "react-router";
import { assert } from "../../support/assert.ts";
import { RoomsSession } from "../../../web/ui/session/session.ts";
import type {
	RoomsManagedApplication,
	RoomsManagedWorkspace,
} from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { RoomMembership } from "../../../web/ui/state/chat/conversation.ts";
import type { AppActs } from "../../../web/ui/state/app_acts.ts";
import type { SessionActs } from "../../../web/ui/session/acts.ts";
import { roomModeratorIssue } from "../../../lib/text/room_authority.ts";

const state = await import("../../../web/ui/state/all.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const { RoomsTab } = await import("../../../web/ui/session/tab.ts");
const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");
const { SessionActsProvider } = await import("../../../web/ui/session/acts.ts");
const { AppActsProvider } = await import("../../../web/ui/state/app_acts.ts");
const { CommitmentProvider } = await import("../../../web/ui/behavior/commitment.tsx");
const { UnsavedForms } = await import("../../../web/ui/state/view/unsaved_forms.ts");
const { SessionProvider } = await import("../../../web/ui/session/context.tsx");
const { RoomCapabilities } = await import("../../../web/ui/cards/RoomCapabilities.tsx");

function claimButton(
	membership: RoomMembership["state"],
	available: boolean,
	facts: { manager: boolean; moderator: boolean },
): string | null {
	const tab = new RoomsTab();
	state.openDir(tab.store, dirId("directory"), "");
	const room = state.ensureRoom(tab.store, dirId("directory"), "room", { persistId: "room" });
	assert(room.type === "room", "fixture room");
	const grants = new Set(room.grants);
	if (facts.moderator) grants.add("steward");
	// The managed projection sets the moderator token and the steward grant from
	// one row fact, and the manager token from the held control.
	const conv = {
		...room,
		membership: membership === "unavailable" ? { state: membership, issue: "" } : { state: membership },
		grants,
		...(facts.manager ? { managerToken: "manager-token" } : {}),
		...(facts.moderator ? { stewardToken: "moderator-token" } : {}),
	};
	state.put(tab.store, conv);
	const held = {
		snapshot: () => Promise.resolve(undefined),
		free() {},
	} as unknown as RoomsManagedWorkspace;
	const session = new RoomsSession(
		{ close: () => Promise.resolve(), free() {} } as unknown as RoomsManagedApplication,
		held,
		held,
		() => {},
	);
	session.permits = () => true;
	const html = renderToStaticMarkup(
		createElement(
			RoomsStoreProvider,
			{ value: tab.store },
			createElement(
				SessionActsProvider,
				{ value: {} as SessionActs },
				createElement(
					AppActsProvider,
					{ value: {} as AppActs },
					createElement(
						CommitmentProvider,
						{ unsavedForms: new UnsavedForms() },
						createElement(
							SessionProvider,
							{ value: session },
							createElement(
								MemoryRouter,
								null,
								createElement(RoomCapabilities, { conv, available, authoritySource: "local" }),
							),
						),
					),
				),
			),
		),
	);
	return html.match(/<button[^>]*id="convcardStewardClaim"[^>]*>[^<]*<\/button>/)?.[0] ?? null;
}

for (
	const [membership, available] of [["joining", false], ["unavailable", false], ["joined", true]] as const
) {
	Deno.test(`a held manager without a moderator offers the claim while membership is ${membership}`, () => {
		const button = claimButton(membership, available, { manager: true, moderator: false });
		assert(button != null, "the claim button is missing");
		assert(button.includes(roomModeratorIssue), "the claim button has another label");
		assert(!/\sdisabled/.test(button), "the claim button is disabled with no authority act running");
	});
	Deno.test(`no held manager hides the claim while membership is ${membership}`, () => {
		assert(
			claimButton(membership, available, { manager: false, moderator: false }) == null,
			"the claim shows without a manager",
		);
	});
	Deno.test(`a held moderator hides the claim while membership is ${membership}`, () => {
		assert(
			claimButton(membership, available, { manager: true, moderator: true }) == null,
			"the claim shows over a held moderator",
		);
	});
}
