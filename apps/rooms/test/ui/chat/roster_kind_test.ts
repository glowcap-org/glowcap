// The word a roster row wears for what a member is comes from what the member declares in that
// room, and from nothing else. Every Rooms bot declares itself a bot as it joins, so a bot wears
// the word from the first presence that names it, before it has said a line, and a member whose
// lines link an agent's turn wears no word it did not declare.
/// <reference lib="dom" />
import { dirId } from "../../../web/ui/rust/directory_id.ts";
import "../../support/match_media.ts";
import "../../support/browser_application.ts";
import { createElement as h } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assertEquals } from "../../support/assert.ts";
import { fakeHandle } from "../../support/attached_link.ts";
import { TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import { applyRoomPresence, type RoomMemberState } from "../../../lib/room/presence.ts";
import { memberProfileLabels } from "../../../lib/text/conversation.ts";
import type { AppActs } from "../../../web/ui/state/app_acts.ts";
import type { SessionActs } from "../../../web/ui/session/acts.ts";

const { RoomsStore } = await import("../../../web/ui/state/store.ts");
const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");
const { AppActsProvider } = await import("../../../web/ui/state/app_acts.ts");
const { SessionActsProvider } = await import("../../../web/ui/session/acts.ts");
const { Members } = await import("../../../web/ui/chat/Members.tsx");
const { openDir } = await import("../../../web/ui/state/rooms/dirs.ts");
const { ensureRoom } = await import("../../../web/ui/state/chat/convs.ts");
const { ModalProvider } = await import("../../../web/ui/behavior/modal.ts");

const home = dirId("127.0.0.1:1");

/** The second line of each roster row, by member, as the pane draws it. */
function words(members: ReadonlyMap<string, RoomMemberState>): Map<string, string> {
	const store = new RoomsStore();
	openDir(store, home, "127.0.0.1:1");
	const conv = ensureRoom(store, home, "general", { persistId: "general" });
	store.set({
		members: new Map([[conv.key, members]]),
		// sam's line links an agent's turn, and sam declares nothing.
		histories: new Map([[conv.key, [{
			kind: "chat",
			id: 1,
			from: "sam",
			text: "",
			mine: false,
			at: 1,
			links: [[TRANSCRIPT_KIND, "turn"]],
		}]]]),
	});
	store.api.getInitialState = store.api.getState;
	const markup = renderToStaticMarkup(
		h(
			RoomsStoreProvider,
			{ value: store },
			h(
				AppActsProvider,
				{ value: fakeHandle<AppActs>({}) },
				h(
					SessionActsProvider,
					{ value: fakeHandle<SessionActs>({}) },
					h(
						ModalProvider,
						null,
						h(Members, {
							conv,
							shown: true,
						}),
					),
				),
			),
		),
	);
	store.dispose();
	const rows = new Map<string, string>();
	for (const [, name, said] of markup.matchAll(/class="name"[^>]*>([^<]*)<.*?class="member-said"[^>]*>([^<]*)</g)) {
		rows.set(name, said);
	}
	return rows;
}

Deno.test("a member wears the kind it declares in the room, and nothing a history suggests", () => {
	let members = applyRoomPresence(new Map(), {
		kind: "roster",
		names: ["helper", "ada", "pat", "sam"],
	});
	members = applyRoomPresence(members, {
		kind: "profiles",
		entries: [
			{ name: "helper", memberKind: "bot", about: "" },
			{ name: "ada", memberKind: "person", about: "Writes the docs" },
			{ name: "pat", memberKind: "assisted", about: "" },
		],
	});
	const said = words(members);
	assertEquals(said.get("helper"), memberProfileLabels.bot, "a bot is named one before it says anything");
	assertEquals(said.get("ada"), "Writes the docs", "a person needs no word");
	assertEquals(said.get("pat"), memberProfileLabels.assisted);
	assertEquals(said.get("sam"), "", "a member whose lines link a turn is not guessed to be a bot");
});
