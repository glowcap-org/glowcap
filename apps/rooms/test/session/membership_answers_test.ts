// A person's act on one membership settles once the session's report says it
// answered that act's generation, and on nothing else: a refused send, a
// failed supervision, and a closed session each end it with their own
// failure, so no press waits on a report that cannot come. Every report
// carries each row's latest answered generation, so a page that reads only
// the newest report still settles, and a row stays busy on every page until
// its act is answered.
import { assertRejects } from "@std/assert";
import { assert, assertEquals } from "../assert.ts";
import { MembershipAnswers } from "../../web/ui/session/managed/membership_answers.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";

const failing = {
	target: { kind: "room", id: "row" },
	reason: "join-uncertain: unknown",
	failure: { status: -12, reason: "", code: "join-uncertain", detail: "" },
};

/** Whether `pending` is still waiting once queued turns have run. */
async function waiting(pending: Promise<unknown>): Promise<boolean> {
	let settled = false;
	pending.then(() => settled = true, () => settled = true);
	for (let turn = 0; turn < 4; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
	return !settled;
}

/** An ask the session answers with `generation`. */
function asked(generation: number): () => Promise<number> {
	return () => Promise.resolve(generation);
}

Deno.test("an act settles on the report that answers its generation, with that report's outcome", async () => {
	const answers = new MembershipAnswers();
	answers.reported({ failures: [failing] });
	assert(answers.failure("row") != null, "the report's failure stands for the row");
	const again = answers.act("row", asked(2));
	answers.reported({ failures: [failing], answered: { other: 2, row: 1 } });
	assert(await waiting(again), "an older answer, or another row's, leaves it waiting");
	answers.reported({ failures: [failing], answered: { row: 2 } });
	await assertRejects(() => again, Error);
	const taken = answers.act("row", asked(3));
	answers.reported({ failures: [], answered: { row: 3 } });
	await taken;
	assertEquals(answers.failure("row"), null);
});

Deno.test("only the newest report is needed: a later report still holds the answer", async () => {
	const answers = new MembershipAnswers();
	const pending = answers.act("row", asked(4));
	assert(await waiting(pending), "the act waits for its answer");
	// The report that answered the act was replaced before this page read it.
	// The next one still carries the row's answered generation.
	answers.reported({ failures: [], answered: { row: 4, other: 5 }, retrying: ["other"] });
	await pending;
	assertEquals(answers.busy("row"), false);
	assertEquals(answers.busy("other"), true, "a retry the report shows under way is busy");
});

Deno.test("a single row retried while every other is settled answers that row alone", async () => {
	const answers = new MembershipAnswers();
	const rows = ["a", "b", "c", "d"];
	const pending = answers.act("b", asked(7));
	await waiting(pending);
	assertEquals([...answers.busyRows()], ["b"], "only the pressed row is busy");
	answers.reported({ failures: [], answered: Object.fromEntries(rows.map((row, at) => [row, at + 1])) });
	assert(await waiting(pending), "an answer below the act's generation leaves it waiting");
	answers.reported({ failures: [], answered: { a: 1, b: 7, c: 3, d: 4 } });
	await pending;
	assertEquals(answers.busyRows().size, 0);
});

Deno.test("two rows retried together each settle on their own generation", async () => {
	const answers = new MembershipAnswers();
	const first = answers.act("a", asked(8));
	const second = answers.act("b", asked(9));
	await waiting(first);
	assertEquals([...answers.busyRows()].sort(), ["a", "b"]);
	answers.reported({ failures: [], answered: { a: 8 }, retrying: ["b"] });
	await first;
	assert(await waiting(second), "the other row still waits");
	assertEquals([...answers.busyRows()], ["b"]);
	answers.reported({ failures: [], answered: { a: 8, b: 9 } });
	await second;
	assertEquals(answers.busyRows().size, 0);
});

Deno.test("a report that arrives before the ask settles still answers the act", async () => {
	const answers = new MembershipAnswers();
	await answers.act("row", () => {
		answers.reported({ failures: [], answered: { row: 1 } });
		return Promise.resolve(1);
	});
	assertEquals(answers.busy("row"), false);
});

Deno.test("a row is busy from the ask until its answer, and listeners hear each change", async () => {
	const answers = new MembershipAnswers();
	let heard = 0;
	answers.subscribe(() => heard++);
	let send = (_: number) => {};
	const pending = answers.act("row", () => new Promise((resolve) => send = resolve));
	assertEquals(answers.busy("row"), true, "an ask on its way is busy");
	assert(heard > 0, "the ask is heard");
	send(2);
	await waiting(pending);
	assertEquals(answers.busy("row"), true, "a taken act is busy until answered");
	answers.reported({ failures: [], answered: { row: 2 } });
	await pending;
	assertEquals(answers.busy("row"), false);
});

Deno.test("a refused send, a failed supervision, and a closed session each end an act", async () => {
	const answers = new MembershipAnswers();
	await assertRejects(() => answers.act("row", () => Promise.reject(new Error("refused"))), Error, "refused");
	assertEquals(answers.busy("row"), false, "a refused ask leaves nothing busy");
	const failed = answers.act("row", asked(1));
	await waiting(failed);
	answers.reported({ sourceFailure: "the session stopped", failure: null });
	await assertRejects(() => failed, Error);
	const closing = answers.act("row", asked(2));
	await waiting(closing);
	answers.stop();
	await assertRejects(() => closing, LocalRefusal);
	await assertRejects(() => answers.act("row", asked(3)), LocalRefusal);
	assertEquals(answers.busyRows().size, 0);
});

Deno.test("a leave has its own id, failure, and answers, apart from every row's", async () => {
	const answers = new MembershipAnswers();
	// A leave id may equal a row id, and still names only the leave.
	const leaving = { ...failing, target: { kind: "leave", id: "row" }, reason: "the room refused the leave" };
	answers.reported({ failures: [leaving] });
	assertEquals(answers.failure("row"), null, "the row's own membership holds no failure");
	assert(answers.leaveFailure("row") != null, "the leave holds its own failure");
	// The row's press settles with the row's own outcome while the leave
	// keeps failing.
	const pressed = answers.act("row", asked(1));
	await waiting(pressed);
	answers.reported({ failures: [leaving], answered: { row: 1 } });
	await pressed;
	// The leave's retry is busy as a leave alone, and only the leave's
	// answer settles it.
	const left = answers.actOnLeave("row", asked(2));
	await waiting(left);
	assertEquals(answers.leaveBusy("row"), true);
	assertEquals(answers.busy("row"), false, "a leave's act busies no row");
	answers.reported({ failures: [leaving], answered: { row: 2 } });
	assert(await waiting(left), "a row's answer settles no leave");
	answers.reported({ failures: [leaving], leavesAnswered: { row: 2 } });
	await assertRejects(() => left, Error);
	assertEquals(answers.leaveBusy("row"), false);
	// A leave another page retries is busy here too.
	answers.reported({ failures: [leaving], leavesRetrying: ["row"] });
	assertEquals([...answers.busyLeaves()], ["row"]);
	assertEquals(answers.busyRows().size, 0);
	const dismissed = answers.actOnLeave("row", asked(3));
	answers.reported({ failures: [], leavesAnswered: { row: 3 } });
	await dismissed;
});

Deno.test("stopping ends an act's wait, and the row stays busy until its answer", async () => {
	const answers = new MembershipAnswers();
	const stop = new AbortController();
	const pending = answers.act("row", asked(1), stop.signal);
	assert(await waiting(pending), "the act waits for its answer");
	stop.abort();
	await pending;
	assertEquals(answers.busy("row"), true, "the session's act goes on");
	answers.reported({ failures: [failing], answered: { row: 1 } });
	assertEquals(answers.busy("row"), false);
	const stopped = new AbortController();
	stopped.abort();
	await answers.act("row", () => Promise.reject(new Error("sent")), stopped.signal);
});
