// Presence narration says who came and went in one notice per moment, without
// changing roster authority.
import { assertEquals } from "../../../support/assert.ts";
import { PresenceNarration } from "../../../../web/ui/session/lines/presence_narration.ts";
import type { Presence } from "../../../../lib/room/presence.ts";
import { describePresence, type PresenceDescription, type PresenceOutcome } from "../../../../lib/text/admission.ts";
import { MAX_ROSTER_SEEN } from "../../../../lib/generated/application_data.ts";

function narrated(maxConversations = 4) {
	const narration = new PresenceNarration(maxConversations);
	const rows: string[] = [];
	const details: (string | undefined)[] = [];
	let retired = false;
	const append = (notice: PresenceDescription) => {
		rows.push(notice.text);
		details.push(notice.details);
		return rows.length - 1;
	};
	const update = (id: number, notice: PresenceDescription) => {
		if (retired) return false;
		rows[id] = notice.text;
		details[id] = notice.details;
		return true;
	};
	return {
		rows,
		details,
		say: (presence: Presence, at: number, conversation = "room", text = "the room's own words") =>
			narration.present(conversation, presence, text, at, append, update),
		retire: () => {
			retired = true;
			rows.length = 0;
			details.length = 0;
		},
	};
}
const crowd = ["annep", "devbot", ...Array.from({ length: 10 }, (_, i) => `crowd-${i + 1}`)];

Deno.test("a crowd that drops together is one notice", () => {
	const room = narrated();
	for (const [i, name] of crowd.entries()) room.say({ kind: "offline", names: [name] }, i);
	assertEquals(room.rows, ["annep, devbot, and 10 others went offline."]);
});

Deno.test("a moment names everyone who left the roster", () => {
	const room = narrated();
	for (const [at, name] of ["Ada", "Bo", "Cy", "Di"].entries()) {
		room.say({ kind: "leave", name }, at);
	}
	assertEquals(room.rows, ["Ada, Bo, and 2 others left."]);
	assertEquals(room.details, ["Ada, Bo, Cy, and Di left."]);
});

Deno.test("another conversation's clock does not close this group's notice", () => {
	const room = narrated();
	room.say({ kind: "join", name: "Ada" }, 1000, "a");
	room.say({ kind: "join", name: "Bo" }, 10000, "b");
	room.say({ kind: "join", name: "Cy" }, 1001, "a");
	assertEquals(room.rows, ["Ada and Cy joined.", "Bo joined."]);
});

Deno.test("an older event opens a fresh moment in the same conversation", () => {
	const room = narrated();
	room.say({ kind: "join", name: "Ada" }, 2000);
	room.say({ kind: "join", name: "Bo" }, 1000);
	room.say({ kind: "join", name: "Cy" }, 1100);
	assertEquals(room.rows, ["Ada joined.", "Bo and Cy joined."]);
});

Deno.test("a moment keeps a distinct disclosure when one of its names comes online", () => {
	const room = narrated();
	room.say({ kind: "offline", names: ["Ada", "Bo", "Cy", "Di"] }, 0);
	room.say({ kind: "join", name: "Ada" }, 1);
	assertEquals(room.rows, ["Ada came online. 3 members went offline."]);
	assertEquals(room.details, ["Ada came online. Bo, Cy, and Di went offline."]);
});

Deno.test("punctuation inside a nickname cannot impersonate a list of members", () => {
	const one = narrated();
	one.say({ kind: "leave", name: "Ada and Bo" }, 0);
	assertEquals(one.rows, ['"Ada and Bo" left.']);
	const group = narrated();
	for (const name of ["Ada", "Bo", "Cy, Jr.", "Di"]) group.say({ kind: "leave", name }, 0);
	assertEquals(group.details, ['Ada, Bo, "Cy, Jr.", and Di left.']);
});

Deno.test("several different outcomes share one compact name budget", () => {
	const outcomes: PresenceOutcome[] = ["joined", "online", "offline", "left", "passed"];
	const members = outcomes.flatMap((outcome, i) =>
		[1, 2, 3].map((n): [string, PresenceOutcome] => [`Member-${i}-${n}`, outcome])
	);
	const notice = describePresence(members);
	assertEquals(notice.text.match(/Member-/g)?.length, 5);
	assertEquals(notice.details?.match(/Member-/g)?.length, members.length);
});

Deno.test("a full moment starts another row and retains every preceding name", () => {
	const room = narrated();
	for (let index = 0; index <= MAX_ROSTER_SEEN; index++) {
		room.say({ kind: "join", name: `Member-${index}` }, index);
	}
	assertEquals(room.rows, [
		`Member-0, Member-1, and ${MAX_ROSTER_SEEN - 2} others joined.`,
		`Member-${MAX_ROSTER_SEEN} joined.`,
	]);
	assertEquals(room.details[0]?.includes(`Member-${MAX_ROSTER_SEEN - 1} joined.`), true);
});

Deno.test("a moment starts a new row on a new calendar day", () => {
	const room = narrated();
	const midnight = new Date(2026, 0, 2).getTime();
	room.say({ kind: "join", name: "Ada" }, midnight - 1);
	room.say({ kind: "join", name: "Bo" }, midnight + 1);
	assertEquals(room.rows, ["Ada joined.", "Bo joined."]);
});

Deno.test("only the most recent conversations retain active moments", () => {
	const room = narrated(2);
	room.say({ kind: "join", name: "Ada" }, 0, "first");
	room.say({ kind: "join", name: "Bo" }, 1, "second");
	room.say({ kind: "join", name: "Cy" }, 2, "third");
	room.say({ kind: "join", name: "Ed" }, 3, "first");
	assertEquals(room.rows, ["Ada joined.", "Bo joined.", "Cy joined.", "Ed joined."]);
});

Deno.test("a crowd online again is one notice", () => {
	const room = narrated();
	for (const [i, name] of crowd.entries()) room.say({ kind: "offline", names: [name] }, i);
	room.say({ kind: "join", name: "Ada" }, 500);
	for (const [i, name] of crowd.entries()) room.say({ kind: "join", name }, 1000 + i);
	room.say({ kind: "offline", names: ["crowd-10"] }, 2000);
	assertEquals(room.rows, [
		"Ada joined. annep, devbot, and 9 others came online. crowd-10 went offline.",
	]);
});

Deno.test("each member's moment comes to one outcome, said in a fixed order", () => {
	const room = narrated();
	room.say({ kind: "leave", name: "Bo" }, 0);
	room.say({ kind: "join", name: "Ada" }, 100);
	room.say({ kind: "offline", names: ["Ada"] }, 200);
	room.say({ kind: "join", name: "Cy" }, 300);
	room.say({ kind: "join", name: "Di" }, 400);
	room.say({ kind: "join", name: "Ed" }, 500);
	assertEquals(room.rows, ["Cy, Di, and Ed joined. Bo left. Ada came and went."]);
});

Deno.test("a nickname claimed again uses the latest spelling", () => {
	for (
		const departure of [{ kind: "offline", names: ["Ada"] }, { kind: "leave", name: "Ada" }] satisfies Presence[]
	) {
		const room = narrated();
		room.say(departure, 0);
		room.say({ kind: "join", name: "ada" }, 1);
		assertEquals(room.rows, ["ada came online."]);
	}
});

Deno.test("the first disconnect after an online-only roster is news", () => {
	const room = narrated();
	room.say({ kind: "roster", names: ["Ada", "Bo"] }, 0, "room", "Ada and Bo are in the room.");
	room.say({ kind: "offline", names: ["Bo"] }, 1);
	assertEquals(room.rows, ["Ada and Bo are in the room.", "Bo went offline."]);
});

Deno.test("a moment ends with its window, its conversation, or its notice", () => {
	const room = narrated();
	room.say({ kind: "join", name: "Ada" }, 0);
	room.say({ kind: "offline", names: ["Ada"] }, 9000);
	room.say({ kind: "join", name: "Ada" }, 9100, "other");
	assertEquals(room.rows, ["Ada joined.", "Ada went offline.", "Ada joined."]);
	// Clearing the log also clears what the next notice may describe.
	room.retire();
	room.say({ kind: "join", name: "Ada" }, 9200);
	assertEquals(room.rows, ["Ada joined."]);
});

Deno.test("arrivals that keep coming are one notice until it has folded long enough", () => {
	const room = narrated();
	// A crowd that comes back over several seconds is one arrival, however long
	// it takes, while no five seconds pass without a change.
	for (const [i, name] of crowd.entries()) room.say({ kind: "join", name }, i * 2000);
	assertEquals(room.rows, ["annep, devbot, and 10 others joined."]);
	// Churn that never pauses still reaches the newest lines of the log.
	for (let at = 24_000; at < 40_000; at += 2000) room.say({ kind: "join", name: `late-${at}` }, at);
	assertEquals(room.rows, ["annep, devbot, and 13 others joined.", "late-30000, late-32000, and 3 others joined."]);
});
