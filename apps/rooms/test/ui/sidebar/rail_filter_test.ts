// What the rail's questions answer, row by row.
//
// The browser proof watches the control hide and show real rooms, which is the
// thing a reader does. This holds the answers underneath it, where every state
// a row can be in is one value away. Two of them never turn up together in a
// live rail: a conversation with its rule still standing lasts about a second
// and a half after a reader arrives, and a rail that is holding an invitation
// is a rail somebody has to have been offered a room in. A question that
// answered either one wrongly would be found by nobody.

import { type DirId, dirId } from "../../../web/ui/rust/directory_id.ts";
import { assertEquals } from "../../support/assert.ts";
import { registrationId } from "../../support/registration.ts";
import { type DirView } from "../../../web/ui/state/rooms/directory.ts";
import type { DmConv, Invitation, RoomConv } from "../../../web/ui/state/chat/conversation.ts";
import { askedNothing, offKey, rowShows, toggleChoice } from "../../../web/ui/controls/list_filter.ts";
import { dirRow, dmRow, inviteRow, railCriteria, roomRow } from "../../../web/ui/sidebar/filter.ts";

const home: DirId = dirId("127.0.0.1:1");

/** The questions a tab with one directory is asked. The directory question
 * offers nothing here, and a question with nothing to choose from hides
 * nothing, so what the rows below are answering is the unread one. */
const criteria = railCriteria(new Map<DirId, DirView>(), home);

/** The rail with the rows already read turned off, and with the rows waiting
 * to be read turned off. Both, because a question with one populated answer
 * cannot be told from a question that hides at random. */
const onlyWaiting = toggleChoice(askedNothing, offKey("unread", "caught-up"));
const onlyRead = toggleChoice(askedNothing, offKey("unread", "unread"));

function room(id: string): RoomConv {
	return {
		type: "room",
		id,
		persistId: "room-" + id,
		key: home + "/" + id,
		dir: home,
		membership: { state: "joined" },
		membershipKind: "participant",
		policy: { visibility: "listed", entry: "open", speaking: "open" },
		earlierHistory: "unasked",
		grants: new Set(),
		standing: null,
		standingPending: false,
		held: false,
		entrance: true,
		policyHeard: true,
	};
}

function line(id: string): DmConv {
	return {
		type: "dm",
		id,
		persistId: "dm-" + id,
		key: "dm:" + id,
		dir: home,
		peerRegistrationId: registrationId(id === "alice" ? 1 : 2),
		nick: "sam",
		line: { state: "live" },
	};
}

Deno.test("a room with lines nobody has read answers the unread question", () => {
	const waiting = roomRow(room("council"), { kind: "unread", count: 2, from: 7 });
	assertEquals(rowShows(criteria, onlyWaiting, waiting), true);
	assertEquals(rowShows(criteria, onlyRead, waiting), false);
});

Deno.test("a room the reader has caught up with is not waiting on them", () => {
	const read = roomRow(room("lobby"), { kind: "caught-up" });
	assertEquals(rowShows(criteria, onlyWaiting, read), false);
	assertEquals(rowShows(criteria, onlyRead, read), true);
});

Deno.test("a rule still standing is a room already read", () => {
	// The rule marks where the reader came in and retires a moment later. It is
	// left behind by reading rather than by anything arriving, so a reader
	// asking the rail where something is waiting for them is not asking for
	// this room.
	const ruled = roomRow(room("orchard"), { kind: "rule-only", from: 7 });
	assertEquals(rowShows(criteria, onlyWaiting, ruled), false);
	assertEquals(rowShows(criteria, onlyRead, ruled), true);
});

Deno.test("a direct line answers the question the same way a room does", () => {
	const waiting = dmRow(line("alice"), { kind: "unread", count: 1, from: 3 });
	const read = dmRow(line("bob"), { kind: "caught-up" });
	assertEquals(rowShows(criteria, onlyWaiting, waiting), true);
	assertEquals(rowShows(criteria, onlyWaiting, read), false);
	assertEquals(rowShows(criteria, onlyRead, waiting), false);
	assertEquals(rowShows(criteria, onlyRead, read), true);
});

Deno.test("a row with no conversation behind it stays in view either way", () => {
	const invite: Invitation = { id: "1", dir: home, label: "orchard", from: "alice" };
	const bare: DirView = {
		id: home,
		address: home,
		transport: "",
		liveRooms: new Map(),
		dmablePeers: new Map(),
		listsAll: true,
		requestedNick: "alice",
		requestedAllocation: "exact",
		nick: "alice",
		saidNick: "alice",
		slot: 0,
		session: "connected",
		overdue: false,
		statusText: "",
		standing: null,
	};
	for (const answers of [askedNothing, onlyWaiting, onlyRead]) {
		assertEquals(rowShows(criteria, answers, inviteRow(invite)), true);
		assertEquals(rowShows(criteria, answers, dirRow(bare, home)), true);
	}
});
