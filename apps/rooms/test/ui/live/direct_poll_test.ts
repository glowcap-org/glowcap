// The direct session read loop: its cadence, its backoff, and what it reports.
import { AGAIN_MOST_MS, AGAIN_MS, pollDirectThread } from "../../../web/ui/live/direct_poll.ts";
import {
	directRecovery,
	type DirectRecoveryEvent,
	type DirectRecoveryRead,
	type DirectRecoveryView,
	updateDirectRecovery,
} from "../../../web/ui/live/direct_recovery.ts";
import { observeDirectRoute } from "../../../web/ui/session/rooms/direct_route.ts";
import { snapshot } from "../../support/viewer.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { PRESENTATION } from "../../../web/ui/behavior/presentation.ts";
import { assert } from "../../support/assert.ts";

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

Deno.test("a fast empty recovery stays quiet and an abandoned read cannot report progress", async () => {
	for (const leave of [false, true]) {
		const clock = manual();
		const result = Promise.withResolvers<DirectRecoveryRead>();
		const phases: DirectRecoveryEvent[] = [];
		const recovery = directRecovery(
			() => result.promise,
			() => true,
			clock.later,
			(phase) => phases.push(phase),
			() => {},
		);
		recovery.start();
		if (leave) {
			recovery.stop();
			await clock.fire();
		}
		result.resolve({ watches: [], retry: false });
		await settle();
		await clock.fire();
		assert(phases.join() === (leave ? "starting" : "starting,quiet"), phases.join());
	}
});

Deno.test("retry holds direct continuation until its whole sequence settles", async () => {
	const clock = manual();
	const phases: DirectRecoveryEvent[] = [];
	const pending: PromiseWithResolvers<DirectRecoveryRead>[] = [];
	const recovery = directRecovery(
		() => {
			const next = Promise.withResolvers<DirectRecoveryRead>();
			pending.push(next);
			return next.promise;
		},
		() => true,
		clock.later,
		(phase) => phases.push(phase),
		() => {},
	);
	recovery.start();
	assert(phases.join() === "starting", "the new worker can take ownership before the presentation delay");
	assert(clock.waits.join() === String(PRESENTATION.connection), "initial feedback uses the connection delay");
	await clock.fire();
	assert(phases.at(-1) === "checking", "a slow initial read explains the wait");
	for (let attempt = 0; attempt < 4; attempt += 1) {
		pending[attempt].resolve({ watches: [], retry: true });
		await settle();
		await clock.fire();
	}
	assert(phases.join() === "starting,checking,pending,pending,pending,retry", phases.join());

	recovery.retry();
	recovery.retry();
	assert(phases.at(-1) === "pending", "retry is pending before the first request settles");
	pending[4].resolve({ watches: ["first"], retry: true });
	await settle();
	recovery.retry();
	await clock.fire();
	assert(phases.at(-1) === "pending", "retry is still pending during the automatic follow-up");
	assert(pending.length === 6, "repeat presses started overlapping recovery");
	pending[5].resolve({ watches: ["first", "second"], retry: false });
	await settle();
	assert(phases.at(-1) === "completed", "only a successful user retry publishes completion");
});

Deno.test("direct continuation ignores an old route's result and retry", async () => {
	const clock = manual();
	const phases: DirectRecoveryEvent[] = [];
	const initial = Promise.withResolvers<DirectRecoveryRead>();
	const retried = Promise.withResolvers<DirectRecoveryRead>();
	let selected = true;
	let attempts = 0;
	const recovery = directRecovery(
		() => attempts++ === 0 ? initial.promise : retried.promise,
		() => selected,
		clock.later,
		(phase) => phases.push(phase),
		() => {},
	);
	recovery.start();
	initial.reject(new Error("disconnected"));
	await settle();
	recovery.retry();
	selected = false;
	retried.resolve({ watches: ["old route"], retry: true });
	await settle();
	await clock.fire();
	recovery.retry();
	assert(phases.join() === "starting,retry,pending", phases.join());
	assert(attempts === 2, "an obsolete route started another recovery");
});

Deno.test("a replacement recovery claims the existing Retry before its read settles", async () => {
	const clock = manual();
	const phases: DirectRecoveryEvent[] = [];
	const held = Promise.withResolvers<DirectRecoveryRead>();
	let reads = 0;
	const worker = () =>
		directRecovery(
			() => ++reads === 1 ? Promise.reject(new Error("disconnected")) : held.promise,
			() => true,
			clock.later,
			(phase) => phases.push(phase),
			() => {},
		);
	const prior = worker();
	prior.start();
	await settle();
	assert(phases.at(-1) === "retry", "the first worker leaves a Retry on screen");
	prior.stop();

	const current = worker();
	current.start();
	assert(phases.at(-1) === "starting", "the replacement publishes before the delayed notice");
	const view: DirectRecoveryView = {
		owner: Symbol(),
		watches: ["current route"],
		phase: "retry",
		retry: prior.retry,
	};
	const resumed = updateDirectRecovery(view, view.owner, current.retry, "starting");
	assert(resumed?.phase === "pending" && resumed.retry === current.retry, "visible Retry belongs to the new read");
	assert(resumed.watches === view.watches, "the recovered watches remain available");
	assert(
		updateDirectRecovery(undefined, view.owner, current.retry, "starting") === undefined,
		"a first read stays quiet",
	);
	assert(
		updateDirectRecovery(view, Symbol(), current.retry, "starting") === undefined,
		"a new grant drops the prior retry",
	);
	prior.retry();
	current.retry();
	assert(reads === 2, "neither the retired nor the already-reading worker starts an extra read");
	held.resolve({ watches: ["current route"], retry: false });
	await settle();
	assert(phases.at(-1) === "quiet", "the replacement settles the automatic read");
});

Deno.test("direct reads survive draft edits but never a withdrawn grant or lost connection", () => {
	const current = snapshot();
	const row = {
		kind: "direct" as const,
		id: "dm",
		directory: "directory",
		peer: "bo",
		access: "access",
		source: "source",
		inbox: "inbox",
		closed: false,
		draft: "",
	};
	current.intent.conversations.push(row);
	const link = { live: true, generation: 1 };
	let interact = true;
	let observe = true;
	const read = observeDirectRoute({
		current,
		link,
		permits: (permission) => permission === "observeWorkspace" ? observe : interact,
	}, row.id);
	const first = read();
	assert(first?.recovery != null, "interaction permits recovery");
	row.draft = "typing";
	assert(read() === first, "typing preserves the read");
	interact = false;
	assert(read()?.recovery === null, "read-only access has no retry");
	interact = true;
	const restored = read();
	assert(
		restored?.recovery != null && restored.recovery !== first.recovery,
		"restoring access owns a fresh recovery",
	);
	observe = false;
	assert(read() === null, "read access was withdrawn");
	observe = true;
	assert(read() !== restored, "restored read dropped the old route");
	link.live = false;
	assert(read() === null, "offline reads are retired");
	link.live = true;
	const revived = read();
	link.generation++;
	assert(read() !== revived, "reconnect replaces handles");
	const previous = read();
	row.inbox = "replacement";
	assert(read() !== previous, "a different inbox replaces the read");
	row.closed = true;
	assert(read() === null, "closed conversations have no route");
});
