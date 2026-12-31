// When the page asks its directory whether the operator lists moved, and
// when an answer makes it read them again.
import { assertEquals } from "../../../support/assert.ts";
import {
	followOperatorLists,
	OPERATOR_LIVE_GAP_MS,
	OPERATOR_LIVE_RETRY_MS,
} from "../../../../web/ui/session/operations/operator_live.ts";

/** A directory whose asks, and a clock whose waits, the test answers. A
 * reread shows the revision in `next`, when one is set. */
function directory() {
	const asks: { since: string; answer(moved: string | null): void; refuse(error: Error): void }[] = [];
	const waits: { ms: number; done(): void }[] = [];
	const at = {
		held: null as string | null,
		selection: "first",
		next: null as string | null,
		rereads: 0,
		took: 0,
		refusals: 0,
		now: 0,
		seen: true,
		back: () => {},
	};
	const live = followOperatorLists({
		held: () => at.held == null ? null : { selection: at.selection, revision: at.held },
		changedSince: (since) =>
			new Promise((answer, refuse) => {
				asks.push({ since, answer, refuse });
			}),
		reread: () => {
			at.rereads += 1;
			at.now += at.took;
			if (at.next != null) at.held = at.next;
			at.next = null;
			return Promise.resolve();
		},
		// A link that ended has its own notice.
		refused: (error) => {
			if (error instanceof Error && error.message === "link ended") return false;
			at.refusals += 1;
			return true;
		},
	}, {
		now: () => at.now,
		wait: (ms) =>
			new Promise((done) => {
				waits.push({ ms, done });
			}),
		seen: () => at.seen,
		onSeen: (listener) => {
			at.back = listener;
			return () => {
				at.back = () => {};
			};
		},
	});
	return { asks, waits, at, live };
}
/** Lets what an answer started run as far as it goes. */
async function settled(): Promise<void> {
	for (let turn = 0; turn < 20; turn += 1) await Promise.resolve();
}

Deno.test("the directory is asked only while a reader has lists open on a page in view", async () => {
	const { asks, at, live } = directory();
	at.held = "4";
	live.arm();
	assertEquals(asks.length, 0, "lists no reader has open were followed");
	at.held = null;
	const close = live.open();
	assertEquals(asks.length, 0, "an ask was sent with no lists shown");
	at.held = "4";
	live.arm();
	live.arm();
	assertEquals(asks.map((ask) => ask.since), ["4"], "one ask is held at a time");
	at.seen = false;
	asks[0].answer("5");
	await settled();
	assertEquals([at.rereads, asks.length], [0, 1], "a hidden page read or asked");
	at.seen = true;
	at.back();
	assertEquals(asks.length, 2, "a page back in view did not ask");
	close();
	asks[1].answer("5");
	await settled();
	assertEquals([at.rereads, asks.length], [0, 2], "closed lists were read or asked for");
});

Deno.test("lists that moved are read again once and followed from what that read shows", async () => {
	const { asks, waits, at, live } = directory();
	at.held = "4";
	live.open();
	// An answer that the lists stood, sooner than a directory holds an ask, waits like a refusal.
	asks[0].answer(null);
	await settled();
	assertEquals([asks.length, waits.map((wait) => wait.ms)], [1, [OPERATOR_LIVE_RETRY_MS]]);
	waits.shift()?.done();
	await settled();
	at.now += OPERATOR_LIVE_RETRY_MS;
	asks[1].answer(null);
	await settled();
	assertEquals([at.rereads, asks.map((ask) => ask.since)], [0, ["4", "4", "4"]], "lists that stood were read again");
	asks.shift();
	at.next = "7";
	asks[1].answer("6");
	await settled();
	assertEquals([at.rereads, asks[2].since, waits.length], [1, "7", 0]);
});

Deno.test("a directory that keeps moving is read no more often than the gap", async () => {
	const { asks, waits, at, live } = directory();
	at.held = "1";
	live.open();
	at.next = "2";
	asks[0].answer("2");
	await settled();
	at.now = 1_000;
	asks[1].answer("3");
	await settled();
	assertEquals([at.rereads, waits.map((wait) => wait.ms)], [1, [OPERATOR_LIVE_GAP_MS - 1_000]]);
	// A read the reader asked for meanwhile is followed from its own revision.
	at.held = "5";
	waits[0].done();
	await settled();
	assertEquals([at.rereads, asks[2].since], [1, "5"]);
});

/** The wait before the second reread, after a first one that took `took`. */
async function waitAfterReread(took: number): Promise<number[]> {
	const { asks, waits, at, live } = directory();
	at.held = "1";
	live.open();
	at.took = took;
	at.next = "2";
	asks[0].answer("2");
	await settled();
	at.now += OPERATOR_LIVE_GAP_MS;
	asks[1].answer("3");
	await settled();
	assertEquals(at.rereads, 1);
	return waits.map((wait) => wait.ms);
}

Deno.test("a reread that took longer than the gap is followed by a wait as long as it took", async () => {
	const slow = 2 * OPERATOR_LIVE_GAP_MS;
	assertEquals(await waitAfterReread(slow), [slow - OPERATOR_LIVE_GAP_MS]);
});

Deno.test("a reread a sleeping page stretched is followed by the retry wait at most", async () => {
	const asleep = 3_600_000;
	assertEquals(await waitAfterReread(asleep), [OPERATOR_LIVE_RETRY_MS - OPERATOR_LIVE_GAP_MS]);
});

Deno.test("a refused ask and a reread that showed nothing new wait before the next ask", async () => {
	const { asks, waits, at, live } = directory();
	at.held = "1";
	live.open();
	asks[0].refuse(new Error("busy"));
	await settled();
	assertEquals([asks.length, waits.map((wait) => wait.ms)], [1, [OPERATOR_LIVE_RETRY_MS]]);
	waits[0].done();
	await settled();
	asks[1].answer("2");
	await settled();
	assertEquals([at.rereads, asks.length, waits[1].ms], [1, 2, OPERATOR_LIVE_RETRY_MS]);
	waits[1].done();
	await settled();
	assertEquals(asks[2].since, "1");
});

Deno.test("lists shown during a wait are followed at once", async () => {
	const { asks, waits, at, live } = directory();
	at.held = "1";
	live.open();
	// The reread is one a read already running stands in for, so it shows nothing.
	asks[0].answer("2");
	await settled();
	assertEquals([at.rereads, asks.length, waits.length], [1, 1, 1]);
	at.held = "2";
	live.arm();
	await settled();
	assertEquals(asks.map((ask) => ask.since), ["1", "2"]);
	// A refused ask waits the same way, and the lists a new link shows end that wait.
	asks[1].refuse(new Error("link ended"));
	await settled();
	assertEquals([asks.length, waits.length], [2, 2]);
	at.held = "7";
	live.arm();
	await settled();
	assertEquals(asks.map((ask) => ask.since), ["1", "2", "7"]);
	waits[0].done();
	waits[1].done();
	await settled();
	assertEquals(asks.length, 3, "a wait that lists ended asked again when its time came");
});

Deno.test("a refusal the directory repeats is said once, until an answer or new lists", async () => {
	const { asks, waits, at, live } = directory();
	at.held = "1";
	const close = live.open();
	/** Refuses the ask held, then lets the wait after it pass. */
	const refuse = async (reason: string) => {
		asks[asks.length - 1].refuse(new Error(reason));
		await settled();
		waits[waits.length - 1].done();
		await settled();
	};
	await refuse("busy");
	await refuse("busy");
	assertEquals(at.refusals, 1, "a repeated refusal was said again");
	at.now += OPERATOR_LIVE_RETRY_MS;
	asks[asks.length - 1].answer(null);
	await settled();
	await refuse("busy");
	assertEquals(at.refusals, 2, "a refusal after an answer went unsaid");
	at.now += OPERATOR_LIVE_RETRY_MS;
	asks[asks.length - 1].answer(null);
	await settled();
	// A link that ended is not the directory refusing, so the refusal after it is said.
	await refuse("link ended");
	await refuse("busy");
	assertEquals(at.refusals, 3, "a lost link hid the refusal after it");
	// The ask held is for lists since replaced, so its refusal does not speak for the new ones.
	at.held = "9";
	live.arm();
	await settled();
	await refuse("busy");
	assertEquals(at.refusals, 3, "an ask for lists since replaced said its refusal");
	await refuse("busy");
	assertEquals(at.refusals, 4, "new lists did not let their refusal be said");
	// A page back in view and a reader opening the lists show no new lists.
	at.back();
	await refuse("busy");
	live.open()();
	await refuse("busy");
	assertEquals(at.refusals, 4, "lists opened or seen again repeated their refusal");
	at.held = "10";
	live.arm();
	await settled();
	await refuse("busy");
	// Another directory's lists at the same revision are other lists.
	at.selection = "second";
	live.arm();
	await refuse("busy");
	assertEquals(at.refusals, 4, "an ask of the directory left said its refusal");
	close();
	await refuse("busy");
	assertEquals(at.refusals, 4, "lists no reader has open said a refusal");
});
