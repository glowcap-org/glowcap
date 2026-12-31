// Session construction keeps the operation failure when retiring its channel fails,
// a drain the Host retries bounds a session only by that session's own deadline,
// and the Host's answer to the end of a transport names the failure it ends with.
import {
	CLOSED,
	DESIGNATOR_SCHEME_ADDRESS,
	DRIVER_MAX_WAIT_MS,
	HOST_ACTION_CLOSE,
	HOST_MEMORY_RETRY_MS,
	HOST_TRANSPORT_CLOSE_MS,
	INVALID_ARGUMENT,
	OK,
	SESSION,
	TIMEOUT,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { Context } from "../context.ts";
import { checkHost, GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { hostS } from "../internal/ffi/host.ts";
import { bareLocator } from "../locator.ts";
import { handshakeBudgetMs } from "../pump.ts";
import { type Channel, Session } from "../session.ts";
import { Ref } from "../value.ts";
import { assert, assertEquals, assertRejects } from "../../test/assert.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import {
	BusyHost,
	callThenEnd,
	deliverTogether,
	holdWrites,
	outcome,
	type Rig,
	StarvingAllocator,
	withRig,
} from "../../test/ending_rig.ts";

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
	const { promise: started, resolve: reading } = Promise.withResolvers<void>();
	const released = Promise.withResolvers<null>();
	const channel: Channel = {
		read() {
			reading();
			return released.promise;
		},
		write: () => Promise.resolve(),
		close: () => released.resolve(null),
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
	assert(host.failuresOf("host.drain") === 2, "the Host did not record each shortage once");
	const gaps = host.failedAt.slice(1, 40).map((at, index) => at - host.failedAt[index]);
	assert(gaps.every((gap) => gap > HOST_MEMORY_RETRY_MS - 1), `retries ran ${Math.min(...gaps)} ms apart`);
});

Deno.test("an action that fails is recorded, and the Host's drains go on", async () => {
	const host = new BusyHost();
	const check = async ({ dialed, service }: Rig) => {
		const inbox = dialed.spawn(() => null);
		// Each failed action announced a reply, which leaves with the next one.
		const replies: Promise<PromiseSettledResult<void>>[] = [];
		const call = () => replies.push(outcome(Promise.resolve(dialed.send(service, "call", [inbox])).then(() => {})));
		for (let failed = 1; failed <= 2; failed++) {
			host.failingActions = 1;
			call();
			while (host.failingActions > 0) await new Promise((resolve) => setTimeout(resolve, 1));
			await new Promise((resolve) => setTimeout(resolve, 1));
			assert(host.drainRetry === null, "a failed action paused the Host's drains");
			assert(host.failuresOf("host.action") === 1, `failed action ${failed} was not recorded once`);
		}
		call();
		const settled = await within(Promise.all(replies), 2_000, "the replies behind the failed actions");
		assert(settled.every((reply) => reply.status === "fulfilled"), "a failed action cost a reply");
	};
	await withRig(check, undefined, undefined, host);
});

Deno.test("a closed Host leaves no drain retry waiting", async () => {
	const host = new BusyHost();
	host.failingPops = 1;
	await host.tryActions();
	const retry = host.drainRetry;
	assert(retry !== null, "the failed drain has no retry");
	await host.close();
	await within(retry, HOST_MEMORY_RETRY_MS / 5, "the retry of a closed Host");
	assert(!host.drainPending, "the closed Host still waits to drain");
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
			const least = grace + HOST_TRANSPORT_CLOSE_MS;
			assert(elapsed > least - 1 && elapsed < least + 3 * HOST_MEMORY_RETRY_MS, `${at}: took ${elapsed} ms`);
			host.failingPops = 0;
			// The retry outlives the session, and runs what the end left queued.
			await within(asked, 2_000, `the unanswered call: ${at}`);
			assert(host.failuresOf("host.drain") === 1, `${at}: the Host did not record its failure once`);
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
	assert(elapsed > 999 && elapsed < 1_000 + 2 * HOST_MEMORY_RETRY_MS, `the handshake took ${elapsed} ms`);
	host.failingPops = 0;
	await host.close();
});

Deno.test("a read that fails after the partner aborted the session is no failure", async () => {
	await withRig(async (rig) => {
		const { accepted, acceptSide, dialed } = rig;
		const read = Promise.withResolvers<never>();
		const reading = Promise.withResolvers<void>();
		deliverTogether(rig, "last", () =>
			acceptSide.read = () => {
				reading.resolve();
				return read.promise;
			});
		accepted.host.publish("last", () => null);
		const held = holdWrites(acceptSide);
		const fetched = outcome(dialed.fetch("last").then(() => {}));
		await within(Promise.all([held.parked, reading.promise]), 2_000, "the held reply");
		// The partner's abort ends the session, and nothing here asked for a close.
		const body = "<8'op:abort4\"gone>";
		const abort = new TextEncoder().encode(`${body.length}:${body}`);
		checkHost(hostS.glowcap_host_session_feed_packet(accepted.raw, abort, BigInt(abort.length)));
		await accepted.host.tryActions();
		read.reject(new Error("the read failed"));
		await new Promise((resolve) => setTimeout(resolve, 1));
		held.resume();
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === "fulfilled", "serve reported a read that lost nothing");
		// best-effort: the partner may still be writing to the channel that closed.
		await outcome(dialed.close());
		await within(fetched, 2_000, "the fetch the abort cut short");
	});
});

Deno.test("a read that fails on an open session is its whole failure", async () => {
	await withRig(async (rig) => {
		const { accepted, acceptSide, dialed } = rig;
		const lost = new Error("the read failed");
		const read = Promise.withResolvers<never>();
		deliverTogether(rig, "service", () => acceptSide.read = () => read.promise);
		await dialed.fetch("service");
		await new Promise((resolve) => setTimeout(resolve, 5));
		read.reject(lost);
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === "rejected" && served.reason === lost, "serve replaced the failed read");
		const closed = await within(outcome(accepted.close()), 2_000, "close");
		assert(closed.status === "rejected" && closed.reason === lost, "close replaced the failed read");
		assert(secondaryFailures(lost).length === 0, `the read cost nothing else: ${secondaryFailures(lost)}`);
	});
});

Deno.test("a failed read is a close's result only while that close still owes output", async () => {
	const closes = [
		{ whole: true, options: { pending: "cancel" }, wait: 0, owes: false, breaks: false },
		{ whole: false, options: { pending: "cancel" }, wait: 0, owes: false, breaks: true },
		{ whole: true, options: { pending: "finish", graceMs: 20 }, wait: 60, owes: false, breaks: false },
		{ whole: false, options: { pending: "finish", graceMs: 20 }, wait: 60, owes: false, breaks: false },
		{ whole: true, options: { pending: "finish", graceMs: null }, wait: 0, owes: true, breaks: false },
		{ whole: false, options: { pending: "finish", graceMs: null }, wait: 0, owes: true, breaks: false },
	] as const;
	for (const { whole, options, wait, owes, breaks } of closes) {
		await withRig(async (rig) => {
			const { accepted, acceptSide, dialed } = rig;
			const at = `${whole ? "Host" : "session"} ${JSON.stringify(options)}`;
			const lost = new Error("the read failed");
			const read = Promise.withResolvers<never>();
			const reading = Promise.withResolvers<void>();
			const readLost = () => {
				reading.resolve();
				return read.promise;
			};
			// A finish runs out of its grace waiting for this answer.
			dialed.host.publish("ask", () => new Promise<null>(() => {}));
			const asking = wait > 0 ? accepted.send(await accepted.fetch("ask"), "ask", []) : Promise.resolve();
			const asked = outcome(asking.then(() => {}));
			await new Promise((resolve) => setTimeout(resolve, 1));
			const broken = new Error("the write failed");
			if (breaks) acceptSide.write = () => Promise.reject(broken);
			const held = holdWrites(acceptSide);
			accepted.host.publish("last", () => null);
			deliverTogether(rig, "last", () => acceptSide.read = readLost);
			const fetched = outcome(dialed.fetch("last").then(() => {}));
			await within(Promise.all([held.parked, reading.promise]), 2_000, `the held reply: ${at}`);
			const closing = outcome(whole ? accepted.host.close(options) : accepted.close(options));
			if (wait > 0) await new Promise((resolve) => setTimeout(resolve, wait));
			read.reject(lost);
			await new Promise((resolve) => setTimeout(resolve, 5));
			// The frame in flight is decided by its own write.
			held.resume();
			const served = await within(rig.acceptedServing, 2_000, `serve: ${at}`);
			const closed = await within(closing, 2_000, `close: ${at}`);
			// A grace the Host's own close spent is the Host's failure, not its sessions'.
			if (wait > 0 && !whole) {
				const late = served.status === "rejected" ? served.reason : null;
				assert(
					late instanceof GlowcapError && late.code === TIMEOUT,
					`${at}: serve hid the spent grace: ${late}`,
				);
				assert(closed.status === "rejected" && closed.reason === late, `${at}: two results`);
			} else if (owes || breaks) {
				const cause = breaks ? broken : lost;
				assert(served.status === "rejected" && served.reason === cause, `${at}: serve hid ${cause}`);
			} else assert(served.status === "fulfilled", `${at}: serve reported the failed read`);
			assert(closed.status === "fulfilled" || closed.reason !== lost || owes, `${at}: close reported the read`);
			// best-effort: the partner may still be writing to the channel that closed.
			await outcome(dialed.close());
			await within(Promise.all([fetched, asked]), 2_000, "the calls the close cut short");
		});
	}
});

// A frame of nine bytes, cut after two.
const CUT_FRAME = new TextEncoder().encode("9:ab");

function cutFrame(channel: Channel): Promise<void> {
	// Take over the stream before writing a partial frame. A queued release
	// after the service fetch must not supply the missing bytes.
	const write = channel.write;
	channel.write = () => Promise.resolve();
	return write(CUT_FRAME);
}

Deno.test("a stream cut inside a frame fails serve with the Host's reason", async () => {
	await withRig(async (rig) => {
		await cutFrame(rig.dialSide);
		rig.dialSide.endWrites();
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === "rejected" && served.reason instanceof GlowcapError, "serve ended clean");
		assertEquals(served.reason.code, SESSION);
		assertEquals(served.reason.abort?.errorName, "TruncatedFrame");
		assertEquals(secondaryFailures(served.reason).length, 0);
		const closed = await within(outcome(rig.accepted.close()), 2_000, "close");
		assert(closed.status === "rejected" && closed.reason === served.reason, "close hid the cut");
	});
});

Deno.test("a close this side makes behind part of a frame is clean", async () => {
	const closes = {
		cancel: (session: Session) => session.close(),
		finish: (session: Session) => session.close({ pending: "finish", graceMs: 1_000 }),
		abandon: (session: Session) => session.closeTransport(),
		"abandon in a behavior": async (session: Session) => {
			const closed = Promise.withResolvers<Promise<void>>();
			const inbox = session.host.spawn(() => {
				closed.resolve(session.closeTransport());
				return null;
			});
			session.host.tell(inbox, "close", []);
			await closed.promise;
		},
	};
	for (const [how, close] of Object.entries(closes)) {
		await withRig(async (rig) => {
			await cutFrame(rig.dialSide);
			await new Promise((resolve) => setTimeout(resolve, 1));
			for (const ending of [outcome(close(rig.accepted)), rig.acceptedServing]) {
				const ended = await within(ending, 2_000, how);
				assert(ended.status === "fulfilled", `${how}: ${ended.status === "rejected" && ended.reason}`);
			}
		});
	}
});

Deno.test("a frame cut under a finish costs only the output the finish still owes", async () => {
	for (const owes of [false, true]) {
		await withRig(async (rig) => {
			const { accepted, acceptSide, dialed, dialSide } = rig;
			dialed.host.publish("ask", () => new Promise<null>(() => {}));
			const target = await accepted.fetch("ask");
			await new Promise((resolve) => setTimeout(resolve, 1));
			const held = owes ? holdWrites(acceptSide) : null;
			// The finish waits for this answer when the stream ends.
			const asked = outcome(accepted.send(target, "ask", []).then(() => {}));
			await new Promise((resolve) => setTimeout(resolve, 1));
			await withVirtualClock(async () => {
				const closing = outcome(accepted.close({ pending: "finish", graceMs: null }));
				await cutFrame(dialSide);
				dialSide.endWrites();
				for (const ending of [closing, rig.acceptedServing]) {
					const ended = await within(ending, 10_000, `owes=${owes}`);
					if (!owes) {
						assert(ended.status === "fulfilled", `the finish owed nothing: ${JSON.stringify(ended)}`);
						continue;
					}
					assert(ended.status === "rejected" && ended.reason instanceof GlowcapError, "the output was lost");
					assertEquals(ended.reason.code, TIMEOUT);
					const later = secondaryFailures(ended.reason);
					assert(later.length === 1 && String(later[0]).includes("QueuedOutputDiscarded"), `lost: ${later}`);
				}
			});
			held?.resume();
			await within(asked, 2_000, "the unanswered call");
		});
	}
});

Deno.test("a finish this side cuts short names the output it owed", async () => {
	for (const broken of [null, new Error("the drive failed")]) {
		await withRig(async (rig) => {
			const { accepted, acceptSide, dialed } = rig;
			const { host } = accepted;
			host.publish("last", () => null);
			const held = holdWrites(acceptSide);
			const fetched = outcome(dialed.fetch("last").then(() => {}));
			await within(held.parked, 2_000, "the held reply");
			const drive = host.tryActions;
			if (broken !== null) {
				host.tryActions = () => {
					host.tryActions = drive;
					return Promise.reject(broken);
				};
			}
			const closing = outcome(accepted.close({ pending: "finish", graceMs: null }));
			if (broken === null) await accepted.closeTransport();
			const closed = await within(closing, 2_000, "close");
			held.resume();
			const served = await within(rig.acceptedServing, 2_000, "serve");
			assert(closed.status === "rejected" && served.status === "rejected", "the lost output went unreported");
			assert(closed.reason === served.reason, "close and serve disagree");
			// The failed drive is why the output was lost, so it comes first.
			const lost: unknown = broken === null ? served.reason : secondaryFailures(broken)[0];
			assert(broken === null || served.reason === broken, `the drive's failure was replaced: ${served.reason}`);
			assert(lost instanceof GlowcapError && lost.code === SESSION, `lost: ${lost}`);
			assertEquals(lost.abort?.errorName, "QueuedOutputDiscarded");
			assertEquals(secondaryFailures(served.reason).length, broken === null ? 0 : 1);
			await within(fetched, 2_000, "the fetch the close cut short");
		});
	}
});

Deno.test("a hello cut short is the opener's failure only when the partner cut it", async () => {
	for (const by of ["partner", "abort", "abort in a behavior", "deadline"] as const) {
		const host = new Host();
		const ended = Promise.withResolvers<null>();
		const waiting = Promise.withResolvers<void>();
		let reads = 0;
		const channel: Channel = {
			read() {
				if (++reads === 1) return Promise.resolve(CUT_FRAME);
				waiting.resolve();
				return ended.promise;
			},
			write: () => Promise.resolve(),
			close: () => ended.resolve(null),
		};
		const abort = new AbortController();
		const budget = by === "deadline" ? 20 : 5_000;
		const dialing = Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:9"), channel, budget, null, {
			signal: abort.signal,
		});
		try {
			const result = outcome(dialing.then(() => {}));
			await within(waiting.promise, 2_000, "the second read");
			if (by === "partner") ended.resolve(null);
			if (by === "abort") abort.abort();
			if (by === "abort in a behavior") {
				const inbox = host.spawn(() => {
					abort.abort();
					return null;
				});
				host.tell(inbox, "abort", []);
			}
			const dialed = await within(result, 2_000, `the handshake: ${by}`);
			assert(dialed.status === "rejected" && dialed.reason instanceof GlowcapError, `${by}: the dial succeeded`);
			const expected = { partner: SESSION, abort: CLOSED, "abort in a behavior": CLOSED, deadline: TIMEOUT };
			assertEquals(dialed.reason.code, expected[by]);
			assertEquals(dialed.reason.abort?.errorName, by === "partner" ? "TruncatedFrame" : undefined);
			assertEquals(secondaryFailures(dialed.reason).length, 0);
		} finally {
			await host.close();
		}
	}
});

Deno.test("held input the Host has no memory to run fails serve with that cause", async () => {
	const allocator = new StarvingAllocator();
	using context = Context.withAllocator(allocator);
	let starve = false;
	let ended = () => {};
	class StarvedHost extends Host {
		// The drain that finds room runs the held input.
		override nextAction(out: Uint8Array): number {
			allocator.starving = starve;
			try {
				const rc = super.nextAction(out);
				if (rc === OK && new DataView(out.buffer).getUint32(0, true) === HOST_ACTION_CLOSE) ended();
				return rc;
			} finally {
				allocator.starving = false;
			}
		}
	}
	for (const how of ["the stream stayed open", "the read failed"]) {
		const host = new StarvedHost(undefined, { context });
		await withRig(
			async (rig) => {
				const { accepted, acceptSide, dialed } = rig;
				const lost = new Error(how);
				const read = Promise.withResolvers<never>();
				deliverTogether(rig, "name-2", () => acceptSide.read = () => read.promise);
				// Closing a channel ends the read that waits on it.
				const close = acceptSide.close;
				acceptSide.close = () => {
					read.reject(lost);
					return close();
				};
				const held = holdWrites(acceptSide, "op:deliver");
				const fetched = Promise.allSettled([0, 1, 2].map((index) => dialed.fetch(`name-${index}`)));
				await within(held.parked, 2_000, "the first reply");
				starve = true;
				if (how === "the read failed") ended = () => read.reject(lost);
				held.resume();
				const served = await within(rig.acceptedServing, 5_000, `serve: ${how}`);
				starve = false;
				ended = () => {};
				assert(
					served.status === "rejected" && served.reason instanceof GlowcapError,
					`${how}: serve ended clean`,
				);
				assertEquals(served.reason.code, SESSION);
				assertEquals(served.reason.abort?.errorName, "OutOfMemory");
				const later = secondaryFailures(served.reason);
				if (how === "the read failed") {
					assert(later.length === 1 && later[0] === lost, `the read was lost: ${later}`);
				} else assert(later.length === 0, `a stream still open had a failure: ${later}`);
				const closed = await within(outcome(accepted.close()), 2_000, `close: ${how}`);
				assert(closed.status === "rejected" && closed.reason === served.reason, `${how}: close hid the cause`);
				await outcome(dialed.close());
				await fetched;
			},
			undefined,
			1,
			host,
		);
	}
});
