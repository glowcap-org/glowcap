// Every page reads the session's membership reports from its activity, the
// owner's page and each attached one alike. A replayed report is as current as
// a live one, because the session holds only its latest.
import { assert, assertEquals } from "../../assert.ts";
import { ActivityDelivery } from "../../../web/ui/session/managed/activity.ts";
import type { MembershipReport } from "../../../web/ui/session/managed/model.ts";
import { FIRST_LINK } from "../../../web/ui/session/managed/link_port.ts";
import { REGISTRATION_UNCERTAIN } from "../../../lib/failure_data.ts";
import { earlierMembershipHeld, leaveFailed } from "../../../lib/text/conversation.ts";
import { dirId } from "../../../web/ui/directory.ts";
import { directoryName } from "../../../web/ui/text.ts";
import * as store from "../../../web/ui/store.ts";
import { fixture } from "./fixture.ts";

const FIRST = { generation: FIRST_LINK };
const reason = "the registration's outcome is unknown";
const leaveReason = "the room no longer answers";

/** Deliver the session's membership `report` to the page, `replayed` or live. */
function deliver(f: ReturnType<typeof fixture>, report: MembershipReport, replayed: boolean, cursor: string) {
	f.projection.activity(
		new ActivityDelivery(
			{
				cursor,
				event: { at: 0, target: { kind: "session", id: "" }, notice: { kind: "membership", report } },
			},
			replayed,
			FIRST,
		).take(),
		replayed,
	);
}

const uncertain: MembershipReport = {
	failures: [{
		target: { kind: "directory", id: "directory" },
		reason,
		failure: { status: -12, reason, code: REGISTRATION_UNCERTAIN, detail: reason },
	}],
	retrying: ["conversation"],
};
const left: MembershipReport = {
	failures: [{
		target: {
			kind: "leave",
			id: "7",
			of: "room",
			directory: "directory",
			name: "kitchen",
			retired: "removed",
		},
		reason: leaveReason,
	}],
};

for (const replayed of [false, true]) {
	Deno.test(`a ${replayed ? "replayed" : "live"} membership report reaches the page through activity`, async () => {
		const f = fixture();
		try {
			store.openDir(f.page.projection, dirId("directory"), "route");
			deliver(f, uncertain, replayed, "1");
			const state = f.page.projection.get();
			assertEquals(state.dirs.get(dirId("directory"))?.registrationUncertain, true);
			assertEquals([...state.membershipBusy], ["conversation"], "the session's retry shows busy");
			assertEquals(f.troubles.length, 1, "a new failure is told once");
			// A failed leave names its room under its own id, and its retry ends
			// on the report that answers that leave.
			deliver(f, left, replayed, "2");
			const leave = f.page.projection.get().leaveFailures.get("7");
			assertEquals(leave?.name, "kitchen");
			assertEquals(f.troubles.at(-1)?.[0], leaveFailed({ of: "room", name: "kitchen", on: null }));
			assertEquals(f.page.projection.get().membershipBusy.size, 0, "an answered retry is not busy");
			assert(f.memberships.leaveFailure("7") != null, "the leave's failure is its own");
			assertEquals(f.memberships.failure("7"), null, "a leave never reads as a row's failure");
			const retry = f.memberships.actOnLeave("7", () => Promise.resolve(1));
			await Promise.resolve();
			assertEquals([...f.page.projection.get().leaveBusy], ["7"], "the press is busy on the page");
			assertEquals(f.page.projection.get().membershipBusy.size, 0, "a leave's press busies no row");
			deliver(f, { failures: [], answered: { 7: 1 } }, replayed, "3");
			assertEquals([...f.page.projection.get().leaveBusy], ["7"], "a row's answer settles no leave");
			deliver(f, { failures: [], leavesAnswered: { 7: 1 } }, replayed, "4");
			await retry;
			assertEquals(f.page.projection.get().leaveBusy.size, 0, "the answered press is not busy");
			assertEquals(f.page.projection.get().leaveFailures.size, 0, "a leave that ended is gone");
			// A leave another page retries shows under way here too.
			deliver(f, { ...left, leavesRetrying: ["7"] }, replayed, "5");
			assertEquals([...f.page.projection.get().leaveBusy], ["7"]);
		} finally {
			f.close();
		}
	});
}

Deno.test("a failed leave names what it leaves, and its directory when a room name is shared", () => {
	const f = fixture();
	try {
		const kitchen = { of: "room", directory: "directory", name: "kitchen" } as const;
		const named = directoryName(dirId("directory"), f.page.projection.get().homeDirectory);
		const leaving = (id: string, target: object): MembershipReport["failures"] => [{
			target: { kind: "leave", id, ...target },
			reason: leaveReason,
		}];
		deliver(f, { failures: leaving("changed", { ...kitchen, retired: "changed" }) }, false, "1");
		assertEquals(f.troubles.at(-1)?.[0], earlierMembershipHeld({ of: "room", name: "kitchen", on: null }));
		// Another directory's room of the same name makes the line name its own.
		store.ensureRoom(f.page.projection, dirId("elsewhere"), "Kitchen");
		deliver(f, { failures: leaving("removed", { ...kitchen, retired: "removed" }) }, false, "2");
		const [said] = f.troubles.at(-1) ?? [];
		assertEquals(said, leaveFailed({ of: "room", name: "kitchen", on: named }));
		deliver(
			f,
			{
				failures: leaving("gone", { of: "direct", directory: "directory", name: "ada", retired: "removed" }),
			},
			false,
			"3",
		);
		assertEquals(f.troubles.at(-1)?.[0], leaveFailed({ of: "direct", name: "ada" }));
		deliver(
			f,
			{
				failures: leaving("dir", { of: "directory", directory: "directory", name: "", retired: "removed" }),
			},
			false,
			"4",
		);
		assertEquals(f.troubles.at(-1)?.[0], leaveFailed({ of: "directory", directory: named }));
		assertEquals([...f.page.projection.get().leaveFailures.keys()], ["dir"]);
	} finally {
		f.close();
	}
});
