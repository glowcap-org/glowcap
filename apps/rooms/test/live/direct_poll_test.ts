// The direct session read loop: its cadence, its backoff, and what it reports.
import { AGAIN_MOST_MS, AGAIN_MS, pollDirectThread } from "../../web/ui/live/direct_poll.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { assert } from "../assert.ts";

/** A scheduler the test fires by hand, recording each wait it was asked for. */
function manual() {
	let queued: { run: () => void; live: boolean } | null = null;
	const waits: number[] = [];
	return {
		waits,
		later: (run: () => void, ms: number) => {
			waits.push(ms);
			const entry = { run, live: true };
			queued = entry;
			return () => {
				entry.live = false;
			};
		},
		async fire() {
			const entry = queued;
			queued = null;
			if (entry?.live) entry.run();
			await Promise.resolve();
			await Promise.resolve();
			await Promise.resolve();
		},
	};
}

function reads(outcomes: Array<"ok" | "fail" | "unread">) {
	const state = { count: 0, reported: [] as unknown[] };
	const read = () => {
		const outcome = outcomes[Math.min(state.count, outcomes.length - 1)];
		state.count += 1;
		if (outcome === "fail") return Promise.reject(new Error("down"));
		if (outcome === "unread") return Promise.reject(new LocalRefusal("session-unread"));
		return Promise.resolve();
	};
	return { state, read };
}

async function settle() {
	for (let at = 0; at < 4; at += 1) await Promise.resolve();
}

Deno.test("a successful read keeps the five second cadence", async () => {
	const clock = manual();
	const { state, read } = reads(["ok"]);
	pollDirectThread(read, clock.later, (e) => state.reported.push(e));
	await settle();
	await clock.fire();
	await clock.fire();
	assert(state.count === 3, `${state.count} reads`);
	assert(clock.waits.join() === [AGAIN_MS, AGAIN_MS, AGAIN_MS].join(), `waits ${clock.waits.join()}`);
	assert(state.reported.length === 0, "a success was reported");
});

Deno.test("failed reads back off and report each time, and a success returns to the cadence", async () => {
	const clock = manual();
	const { state, read } = reads(["fail", "fail", "fail", "ok"]);
	pollDirectThread(read, clock.later, (e) => state.reported.push(e));
	await settle();
	await clock.fire();
	await clock.fire();
	await clock.fire();
	assert(clock.waits.join() === "5000,10000,20000,5000", `waits ${clock.waits.join()}`);
	assert(state.reported.length === 3, `${state.reported.length} reports`);
});

Deno.test("the wait stops doubling at the bound", async () => {
	const clock = manual();
	const { state, read } = reads(["fail"]);
	pollDirectThread(read, clock.later, (e) => state.reported.push(e));
	await settle();
	for (let at = 0; at < 8; at += 1) await clock.fire();
	assert(Math.max(...clock.waits) === AGAIN_MOST_MS, `waits ${clock.waits.join()}`);
});

Deno.test("session-unread is neither reported nor waited out", async () => {
	const clock = manual();
	const { state, read } = reads(["unread"]);
	pollDirectThread(read, clock.later, (e) => state.reported.push(e));
	await settle();
	await clock.fire();
	assert(clock.waits.join() === "5000,5000", `waits ${clock.waits.join()}`);
	assert(state.reported.length === 0, "an expected refusal was reported");
});

Deno.test("cancelling stops further reads", async () => {
	const clock = manual();
	const { state, read } = reads(["ok"]);
	const stop = pollDirectThread(read, clock.later, (e) => state.reported.push(e));
	await settle();
	stop();
	await clock.fire();
	assert(state.count === 1, `${state.count} reads after cancel`);
});
