// Session construction keeps the operation failure when retiring its channel fails,
// and a drain the Host retries bounds a session only by that session's own deadline.
import {
	CLOSED,
	DESIGNATOR_SCHEME_ADDRESS,
	DRIVER_MAX_WAIT_MS,
	DRIVER_MEMORY_RETRY_MS,
	DRIVER_TRANSPORT_CLOSE_MS,
	INVALID_ARGUMENT,
	TIMEOUT,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
import { handshakeBudgetMs } from "../pump.ts";
import { type Channel, Session } from "../session.ts";
import { Ref } from "../value.ts";
import { assert, assertEquals, assertRejects } from "../../test/assert.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import { BusyHost, callThenEnd, outcome, type Rig, withRig } from "../../test/ending_rig.ts";

for (const side of ["dial", "accept"] as const) {
	for (const phase of ["open", "handshake"] as const) {
		for (const retirement of ["throw", "reject"] as const) {
			Deno.test(`${side} preserves ${phase} failure when channel retirement ${retirement}s`, async () => {
				const host = new Host();
				const primary = Object.freeze(new Error("handshake read failed"));
				const cleanup = new Error("channel retirement failed");
				let closes = 0;
				const channel: Channel = {
					read: () => Promise.reject(primary),
					write: () => Promise.resolve(),
					close() {
						closes++;
						if (retirement === "reject") return Promise.reject(cleanup);
						throw cleanup;
					},
				};
				if (phase === "open") await host.close();
				try {
					const establish = side === "dial"
						? Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:1"), channel, 1000, null)
						: Session.establishAccepted(host, {
							transport: "tcp",
							designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
							serverDesignator: "127.0.0.1:1",
							channel,
							verifiedChannelKey: null,
						}, 1000);
					const observed = await assertRejects(() => establish);
					if (phase === "open") {
						assert(
							observed instanceof GlowcapError && observed.code === CLOSED,
							"cleanup replaced Host refusal",
						);
					} else {
						assertEquals(observed, primary);
					}
					assertEquals(closes, 1);
					const secondary = secondaryFailures(observed);
					assertEquals(secondary.length, 1);
					assertEquals(secondary[0], cleanup);
				} finally {
					await host.close();
				}
				assertEquals(closes, 1);
			});
		}
	}
}

Deno.test("Host.enliven refuses with would-block while the peer's handshake is in flight", async () => {
	const host = new Host();
	let reading!: () => void;
	const started = new Promise<void>((resolve) => reading = resolve);
	let release!: () => void;
	const released = new Promise<null>((resolve) => release = () => resolve(null));
	const channel: Channel = {
		read() {
			reading();
			return released;
		},
		write: () => Promise.resolve(),
		close: release,
	};
	const dial = Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:1"), channel, 5000, null);
	const settled = dial.then(() => null, (error: unknown) => error);
	try {
		await started;
		const refusal = await assertRejects(() => host.enliven("ocapn://127.0.0.1%3A1.tcp/s/Z3JlZXRlcg"));
		assert(
			refusal instanceof GlowcapError && refusal.code === WOULD_BLOCK,
			"enliven over a handshaking peer was not refused as would-block",
		);
	} finally {
		channel.close();
		await settled;
		await host.close();
	}
});

Deno.test("a parked accept counts its handshake budget from the partner's first bytes", async () => {
	const host = new Host();
	const budgetMs = 4321;
	const parked = Promise.withResolvers<void>();
	const arrival = Promise.withResolvers<Uint8Array>();
	const stalled = Promise.withResolvers<void>();
	const ended = Promise.withResolvers<null>();
	let reads = 0;
	const channel: Channel = {
		// The partner arrives after the park, sends nothing useful, and stalls.
		read() {
			if (++reads === 1) {
				parked.resolve();
				return arrival.promise;
			}
			stalled.resolve();
			return ended.promise;
		},
		write: () => Promise.resolve(),
		close: () => ended.resolve(null),
	};
	// The budget's own timers, held instead of run, so the test is the clock.
	const budgets: (() => void)[] = [];
	const realSetTimeout = globalThis.setTimeout;
	const install = (value: unknown) =>
		Object.defineProperty(globalThis, "setTimeout", { value, configurable: true, writable: true });
	install((handler: () => void, delay = 0) => {
		if (delay !== budgetMs) return realSetTimeout(handler, delay);
		budgets.push(handler);
		return 0;
	});
	try {
		const accepting = assertRejects(() =>
			Session.establishAccepted(host, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: "127.0.0.1:1",
				channel,
				verifiedChannelKey: null,
			}, { afterFirstInboundMs: budgetMs })
		);
		await parked.promise;
		assertEquals(budgets.length, 0);
		arrival.resolve(new Uint8Array(0));
		await stalled.promise;
		assertEquals(budgets.length, 1);
		budgets[0]();
		const observed = await accepting;
		assert(observed instanceof GlowcapError && observed.code === TIMEOUT, `stalled partner: ${observed}`);
	} finally {
		install(realSetTimeout);
		await host.close();
	}
});

Deno.test("a handshake budget no timer can honor is refused", () => {
	for (const ms of [Number.NaN, -1, 0.5, 1.5, Number.POSITIVE_INFINITY, DRIVER_MAX_WAIT_MS + 1]) {
		let refused: unknown;
		try {
			handshakeBudgetMs(ms);
		} catch (error) {
			refused = error;
		}
		assert(refused instanceof GlowcapError && refused.code === INVALID_ARGUMENT, `${ms} was accepted`);
	}
	for (const ms of [1, DRIVER_MAX_WAIT_MS]) assertEquals(handshakeBudgetMs(ms), ms);
	for (const unbounded of [null, 0]) assertEquals(handshakeBudgetMs(unbounded), null);
});

// The drain tests run on the virtual clock, so no retry sleeps its real interval.
// Its sums round, so each lower bound allows a millisecond.

Deno.test("an open session outlasts failed drains, and no later call hears of them", async () => {
	const host = new BusyHost();
	const check = async (rig: Rig) => {
		await withVirtualClock(async () => {
			host.failingPops = 40;
			const inbox = rig.dialed.spawn((_verb, args) => {
				rig.heard.push(args[0]);
				return null;
			});
			const reply = await within(rig.dialed.send(rig.service, "call", [inbox]), 5_000, "the held call");
			assert(reply === "done" && rig.heard.length === 5, "the session lost output");
			// A drain no caller waits for fails too.
			host.failingPops = 2;
			host.scheduleKick();
			while (host.drainPending) await new Promise((resolve) => setTimeout(resolve, 100));
		});
		assert(host.failingPops === 0, "a drain that should fail never ran");
		// The later calls belong to another session on the same Host.
		const later = async ({ accepted, dialed }: Rig) => {
			dialed.host.publish("name", () => "answer");
			const named = await accepted.fetch("name");
			assert(named instanceof Ref && await accepted.send(named, "ask", []) === "answer", "a later call failed");
		};
		await withRig(later, undefined, undefined, host);
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === "fulfilled", "the session reported the Host's failed drain");
	};
	await withRig(check, undefined, undefined, host);
	assert(host.drainFailures() === 2, "the Host did not record each shortage once");
	const gaps = host.failedAt.slice(1, 40).map((at, index) => at - host.failedAt[index]);
	assert(gaps.every((gap) => gap > DRIVER_MEMORY_RETRY_MS - 1), `retries ran ${Math.min(...gaps)} ms apart`);
});

Deno.test("a drain that never recovers holds an ending session only to its deadline", async () => {
	const finish = { pending: "finish", graceMs: 1_000 } as const;
	const endings = [["the partner's stream ends", 0, null], ["cancel", 0, {}], ["finish", 1_000, finish]] as const;
	for (const [at, grace, options] of endings) {
		const host = new BusyHost();
		const check = async (rig: Rig) => {
			const { accepted, dialed } = rig;
			dialed.host.publish("ask", () => new Promise<null>(() => {}));
			const target = await accepted.fetch("ask");
			// A finish waits for this answer until its grace runs out.
			const asked = outcome(accepted.send(target, "ask", []).then(() => {}));
			await new Promise((resolve) => setTimeout(resolve, 1));
			const fail = () => host.failingPops = Infinity;
			let called: Promise<unknown> = Promise.resolve();
			const elapsed = await withVirtualClock(async () => {
				let ending = rig.acceptedServing;
				fail();
				if (options === null) called = callThenEnd(rig);
				else ending = outcome(accepted.close(options));
				const ended = await within(ending, 10_000, at);
				assert(ended.status === "rejected", `${at}: the session ended clean`);
				const failure: unknown = ended.reason;
				assert(failure instanceof GlowcapError && failure.code === TIMEOUT, `${at}: ${failure}`);
				const lost = secondaryFailures(failure).some((later) =>
					String(later).includes("QueuedOutputDiscarded")
				);
				assert(lost === (options === null), `${at}: discarded ${secondaryFailures(failure)}`);
				const served = await within(rig.acceptedServing, 2_000, `serve: ${at}`);
				assert(served.status === "rejected" && served.reason === failure, `${at}: serve hid the deadline`);
			});
			const least = grace + DRIVER_TRANSPORT_CLOSE_MS;
			assert(elapsed > least - 1 && elapsed < least + 3 * DRIVER_MEMORY_RETRY_MS, `${at}: took ${elapsed} ms`);
			host.failingPops = 0;
			// The retry outlives the session, and runs what the end left queued.
			await within(asked, 2_000, `the unanswered call: ${at}`);
			assert(host.drainFailures() === 1, `${at}: the Host did not record its failure once`);
			// best-effort: the partner may still be writing to the channel that closed.
			await outcome(dialed.close());
			await within(called, 2_000, `the partner's call: ${at}`);
		};
		await withRig(check, undefined, undefined, host);
	}
});

Deno.test("a drain that never recovers leaves a handshake its own deadline", async () => {
	const host = new BusyHost();
	host.failingPops = Infinity;
	const elapsed = await withVirtualClock(async () => {
		const [channel] = channelPair(1 << 16);
		const dialing = Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:9"), channel, 1_000, null);
		const result = await within(outcome(dialing.then(() => {})), 5_000, "the handshake");
		assert(
			result.status === "rejected" && result.reason instanceof GlowcapError && result.reason.code === TIMEOUT,
			"the handshake did not time out",
		);
	});
	assert(elapsed > 999 && elapsed < 1_000 + 2 * DRIVER_MEMORY_RETRY_MS, `the handshake took ${elapsed} ms`);
	host.failingPops = 0;
	await host.close();
});
