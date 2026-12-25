// Session writes over bounded channels, retirement callbacks, and task failures.
import {
	CLOSED,
	CODEC,
	DESIGNATOR_SCHEME_ADDRESS,
	DESIGNATOR_SCHEME_KEY,
	FRAME_TOO_LARGE,
	HOST_TRANSPORT_CLOSE_MS,
	TIMEOUT,
} from "@glowcap/abi";
import { checkHost, GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { hostS } from "../internal/ffi/host.ts";
import { ab } from "../internal/seam.ts";
import { encodeCloseOptions, lifecycleClosed, monotonicNowMs } from "../lifecycle.ts";
import { bareLocator } from "../locator.ts";
import { type Channel, Session } from "../session.ts";
import { Connector } from "../transport.ts";
import { assert } from "../../test/assert.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import { deliverTogether, failReadUnderClose, holdWrites, outcome, withRig } from "../../test/ending_rig.ts";

Deno.test("a pending dial can drain its own cancellation before acknowledging retirement", async () => {
	const host = new Host();
	const started = Promise.withResolvers<void>();
	const beginCancel = Promise.withResolvers<void>();
	const drained = Promise.withResolvers<void>();
	const retire = Promise.withResolvers<void>();
	let aborted = false;
	host.installConnectors([
		new Connector(["tcp"], async (owner, _locator, { signal }) => {
			started.resolve();
			await beginCancel.promise;
			// Queue core cancellation without starting a competing Host close drain.
			checkHost(hostS.glowcap_host_close(owner.raw, ab(encodeCloseOptions()), monotonicNowMs()));
			await owner.kickActions();
			aborted = signal?.aborted === true;
			drained.resolve();
			await retire.promise;
			throw new Error("scripted dial retired");
		}),
	]);
	const fetched = Promise.allSettled([host.fetchAt(bareLocator("tcp", "127.0.0.1:9012"), "service")]);
	try {
		await within(started.promise, 2_000, "pending dial");
		await host.kickActions();
		beginCancel.resolve();
		await within(drained.promise, 2_000, "pending dial cancellation drain");
		assert(aborted, "the cancellation did not reach the worker");

		const state = new Uint8Array(4);
		checkHost(hostS.glowcap_host_close_progress(host.raw, monotonicNowMs(), ab(state)));
		assert(!lifecycleClosed(new DataView(state.buffer).getUint32(0, true)), "close acknowledged a live worker");
	} finally {
		beginCancel.resolve();
		retire.resolve();
		await within(host.close(), 2_000, "Host close after pending dial retirement");
	}
	const [outcome] = await fetched;
	assert(outcome.status === "rejected", "the cancelled fetch settled successfully");
});

/** Host close must refuse with TIMEOUT and `message` within one close deadline
 * of a virtual clock. */
async function assertCloseTimesOut(host: Host, message: string): Promise<void> {
	let closed: PromiseSettledResult<void> | undefined;
	const waited = await withVirtualClock(async () => {
		[closed] = await within(Promise.allSettled([host.close()]), 3_000, "Host close past its deadline");
	});
	assert(closed?.status === "rejected", "the Host close hid its missed deadline");
	assert(
		closed.reason instanceof GlowcapError && closed.reason.code === TIMEOUT &&
			closed.reason.message.includes(message),
		`the Host close reported ${String(closed.reason)}`,
	);
	assert(host.released, "the missed deadline left the Host unreleased");
	assert(waited <= HOST_TRANSPORT_CLOSE_MS + 1, `the Host close took ${waited} ms`);
}

/** Run `check` over an established session's dialing Host and channel. */
async function withDialed(check: (dialer: Host, channel: Channel) => Promise<void>): Promise<void> {
	const exporter = new Host();
	const dialer = new Host();
	try {
		const [dialSide, acceptSide] = channelPair(4096);
		const designator = "127.0.0.1:9014";
		await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		await check(dialer, dialSide);
	} finally {
		await dialer.close().catch(() => {});
		await exporter.close().catch(() => {});
	}
}

Deno.test("a Host close reports an established partner that never reads", async () => {
	await withDialed(async (dialer, channel) => {
		const stopped = Promise.withResolvers<void>();
		const closeChannel = channel.close;
		channel.write = async () => {
			await stopped.promise;
			throw new Error("channel closed");
		};
		channel.close = () => {
			stopped.resolve();
			return closeChannel();
		};
		await assertCloseTimesOut(dialer, "the partner did not read the session's close");
	});
});

Deno.test("a channel whose own close never settles ends with the session's one deadline", async () => {
	for (const unread of [false, true]) {
		await withDialed(async (dialer, channel) => {
			const stopped = Promise.withResolvers<void>();
			const closeChannel = channel.close;
			if (unread) channel.write = () => stopped.promise.then(() => Promise.reject(new Error("channel closed")));
			channel.close = () => {
				closeChannel();
				stopped.resolve();
				return new Promise<void>(() => {});
			};
			// An unread partner used up the deadline, so it is the cause.
			const late = unread ? "the partner did not read" : "the channel did not finish closing";
			await assertCloseTimesOut(dialer, late);
		});
	}
});

Deno.test("a Host close reports a partner that never reads its hello", async () => {
	const host = new Host();
	// The partner reads nothing: the hello parks, and only `close` ends it.
	const parked = Promise.withResolvers<void>();
	const stopped = Promise.withResolvers<null>();
	const channel: Channel = {
		read: () => stopped.promise,
		write: async () => {
			parked.resolve();
			await stopped.promise;
			throw new Error("channel closed");
		},
		close: () => stopped.resolve(null),
	};
	const establishing = Promise.allSettled([
		Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:9013"), channel, null, null),
	]);
	try {
		await within(parked.promise, 2_000, "hello write");
		await assertCloseTimesOut(host, "the partner did not read the session's close");
		const [established] = await within(establishing, 2_000, "establishment after close");
		assert(
			established.status === "rejected" && established.reason instanceof GlowcapError &&
				established.reason.code === CLOSED,
			"an unread channel established a session",
		);
	} finally {
		stopped.resolve(null);
	}
});

Deno.test("graceful finishing preserves a new sealed-channel failure", async () => {
	const exporter = new Host();
	const dialer = new Host();
	let releaseTurn = () => {};
	try {
		const turn = new Promise<null>((resolve) => releaseTurn = () => resolve(null));
		let entered = () => {};
		const called = new Promise<void>((resolve) => entered = resolve);
		exporter.publish("hold", () => {
			entered();
			return turn;
		});
		const [dialSide, acceptSide] = channelPair(4096);
		const designator = exporter.sealedDesignator();
		exporter.setAdvertisedLocator(bareLocator("noise-tcp", designator));
		dialer.setAdvertisedLocator(bareLocator("noise-tcp", dialer.sealedDesignator()));
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "noise-tcp",
				designatorScheme: DESIGNATOR_SCHEME_KEY,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("noise-tcp", designator), dialSide, 5_000, null),
		]);
		const acceptedServing = accepted.serve().catch(() => {});
		const hold = await dialed.fetch("hold");
		const pending = dialed.send(hold, "wait", []).catch(() => {});
		await within(called, 1_000, "pending call admitted");
		const finishing = dialed.close({ pending: "finish", graceMs: null });
		const observed = Promise.allSettled([finishing]);
		// One complete record with an invalid authentication tag.
		await acceptSide.write(Uint8Array.of(0, 16, ...new Uint8Array(16)));
		const [result] = await within(observed, 1_000, "sealed failure during finish");
		assert(
			result.status === "rejected" && result.reason instanceof GlowcapError,
			"graceful finishing hid a new sealed-channel failure",
		);
		assert(
			result.reason.code === CLOSED && result.reason.message.includes("DecryptFailed"),
			"finish lost the native sealed-channel cause",
		);
		await pending;
		releaseTurn();
		await accepted.close().catch(() => {});
		await acceptedServing;
	} finally {
		releaseTurn();
		await dialer.close().catch(() => {});
		await exporter.close().catch(() => {});
	}
});

Deno.test("local cancellation before the reader starts remains a clean close", async () => {
	const exporter = new Host();
	const dialer = new Host();
	try {
		const [dialSide, acceptSide] = channelPair(4096);
		const designator = "127.0.0.1:9011";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		const acceptedServing = accepted.serve().catch(() => {});
		const closing = dialed.close();
		await within(Promise.all([closing, dialed.serve()]), 1_000, "local close with a late reader");
		await dialed.close();
		await accepted.close();
		await acceptedServing;
	} finally {
		await dialer.close();
		await exporter.close();
	}
});

Deno.test("a feed refusal precedes failure to deliver its abort", async () => {
	for (const [chunk, code] of [["this is not a frame", CODEC], ["2000000:", FRAME_TOO_LARGE]] as const) {
		for (const failWrite of [false, true]) {
			const exporter = new Host();
			const dialer = new Host();
			try {
				const [dialSide, acceptSide] = channelPair(4096);
				const designator = "127.0.0.1:9011";
				const [accepted, dialed] = await Promise.all([
					Session.establishAccepted(exporter, {
						transport: "tcp",
						designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
						serverDesignator: designator,
						channel: acceptSide,
						verifiedChannelKey: null,
					}, 5_000),
					Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
				]);
				const acceptedServing = accepted.serve().catch(() => {});
				const writeFailure = new Error("abort delivery failed");
				dialSide.read = () => Promise.resolve(new TextEncoder().encode(chunk));
				if (failWrite) dialSide.write = () => Promise.reject(writeFailure);
				const serving = await Promise.allSettled([within(dialed.serve(), 1_000, "refused feed")]);
				const result = serving[0];
				assert(
					result.status === "rejected" && result.reason instanceof GlowcapError,
					"feed refusal lost its type",
				);
				const refusal = result.reason;
				assert(refusal.code === code, "abort delivery replaced the refused feed");
				if (code === CODEC) assert(refusal.abort?.errorName === "MalformedFrame", "typed abort disappeared");
				for (let repeat = 0; repeat < 2; repeat++) {
					const [closed] = await Promise.allSettled([within(dialed.close(), 1_000, "terminal close")]);
					assert(
						closed.status === "rejected" && closed.reason === refusal,
						"close lost the exact feed refusal",
					);
				}
				const secondary = secondaryFailures(refusal);
				if (failWrite) assert(secondary[0] === writeFailure, "exact abort delivery failure disappeared");
				else assert(secondary.length === 0, "successful abort delivery acquired a failure");
				await accepted.close().catch(() => {});
				await acceptedServing;
			} finally {
				await dialer.close().catch(() => {});
				await exporter.close().catch(() => {});
			}
		}
	}
});

Deno.test("a pipe smaller than a frame carries both directions at once", async () => {
	const exporter = new Host();
	const dialer = new Host();
	const serving: Promise<void>[] = [];
	try {
		exporter.publish("echo", (_verb, args) => args[0]);
		const [dialSide, acceptSide] = channelPair(64);
		const designator = "127.0.0.1:9011";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		serving.push(accepted.serve().catch(() => {}), dialed.serve().catch(() => {}));
		const echo = await dialed.fetch("echo");
		const exchange = Promise.all([0, 1, 2, 3].map(async (index) => {
			const reply = await dialed.send(echo, "echo", [new Uint8Array(4096).fill(index)]);
			assert(
				reply instanceof Uint8Array && reply.length === 4096 && reply.every((byte) => byte === index),
				`echo ${index} returned other bytes`,
			);
		}));
		await within(exchange, 10_000, "both peers kept reading while their writes waited");
	} finally {
		await dialer.close();
		await exporter.close();
		await Promise.all(serving);
	}
});

Deno.test("a throwing close listener cannot strand a bounded channel or skip another listener", async () => {
	const exporter = new Host();
	const dialer = new Host();
	const serving: Promise<void>[] = [];
	let removeListener = () => {};
	try {
		const [dialSide, acceptSide] = channelPair(64);
		let retired = 0;
		const closeChannel = dialSide.close;
		dialSide.close = () => {
			retired++;
			return closeChannel();
		};
		const designator = "127.0.0.1:9011";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		serving.push(accepted.serve().catch(() => {}), dialed.serve().catch(() => {}));
		const failure = new Error("close listener sentinel");
		let first = 0;
		let later = 0;
		removeListener = dialed.onClose(() => {
			first++;
			throw failure;
		});
		dialed.onClose(() => later++);
		let observed: unknown;
		try {
			await within(dialed.close(), 1_000, "session retirement");
		} catch (error) {
			observed = error;
		}
		try {
			dialer.drainGc();
		} catch (error) {
			observed = error;
		}
		assert(first === 1 && later === 1, `close listeners ran ${first} and ${later} times`);
		assert(retired === 1, "the listener prevented channel retirement");
		assert(observed === failure, "the exact listener failure was lost");
		await dialed.close();
		assert(first === 1 && later === 1, "repeated close reran listeners");
		assert(retired === 1, "repeated close retired the channel again");
	} finally {
		removeListener();
		await dialer.close().catch(() => {});
		await exporter.close().catch(() => {});
		await Promise.all(serving);
	}
});

Deno.test("the Host retains an unexpected writer task failure", async () => {
	for (const closeHost of [false, true]) {
		for (const failure of [new Error("unexpected writer sentinel"), null, undefined, false, 0, -0, NaN, ""]) {
			const host = new Host();
			try {
				const writer = Promise.reject(failure);
				host.trackSessionWriter(writer);
				await writer.catch(() => {});
				let caught = false;
				let observed: unknown;
				try {
					if (closeHost) await host.close();
					else host.drainGc();
				} catch (error) {
					caught = true;
					observed = error;
				}
				assert(caught && Object.is(observed, failure), `the writer failure ${String(failure)} was lost`);
				if (closeHost) {
					assert(host.released, "the writer failure interrupted Host release");
					let repeated: unknown;
					let repeatedCaught = false;
					try {
						await host.close();
					} catch (error) {
						repeatedCaught = true;
						repeated = error;
					}
					assert(repeatedCaught && Object.is(repeated, failure), "repeated Host close lost its outcome");
				}
			} finally {
				await host.close().catch(() => {});
			}
		}
	}
});

Deno.test("Host close retains a falsy transport retirement failure", async () => {
	for (const failure of [null, undefined, false, 0, -0, NaN, ""]) {
		const host = new Host();
		try {
			const closing = host.close();
			host.trackSessionRetirement(Promise.reject(failure));
			let caught = false;
			let observed: unknown;
			try {
				await closing;
			} catch (error) {
				caught = true;
				observed = error;
			}
			assert(caught && Object.is(observed, failure), `the retirement failure ${String(failure)} was lost`);
		} finally {
			await host.close().catch(() => {});
		}
	}
});

Deno.test("a close listener failure cannot interrupt Host teardown", async () => {
	const exporter = new Host();
	const dialer = new Host();
	const serving: Promise<void>[] = [];
	try {
		const [dialSide, acceptSide] = channelPair(64);
		const designator = "127.0.0.1:9011";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		serving.push(accepted.serve().catch(() => {}), dialed.serve().catch(() => {}));
		const failure = new Error("Host close listener sentinel");
		dialed.onClose(() => {
			throw failure;
		});
		let observed: unknown;
		try {
			await within(dialer.close(), 1_000, "Host retirement despite callback failure");
		} catch (error) {
			observed = error;
		}
		assert(dialer.released, "the callback failure interrupted FFI Host retirement");
		assert(observed === failure, "Host close did not report the exact callback failure");
	} finally {
		await dialer.close().catch(() => {});
		await exporter.close().catch(() => {});
		await Promise.all(serving);
	}
});

/** Two sessions over one pipe pair; the accepted side's channel close is the
 * given one. The dialer closes, so the core ends the accepted side on the
 * partner's abort and nothing the accepted application did. */
async function serveUntilPartnerAborts(
	closeAccepted: (close: () => void) => void | Promise<void>,
): Promise<{ readonly outcome: PromiseSettledResult<void> }> {
	const exporter = new Host();
	const dialer = new Host();
	try {
		const [dialSide, acceptSide] = channelPair(4096);
		const inner = acceptSide.close;
		acceptSide.close = () => closeAccepted(inner);
		const designator = "127.0.0.1:9011";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		const acceptedServing = accepted.serve();
		const dialedServing = dialed.serve();
		await dialed.close();
		const [outcome] = await within(
			Promise.allSettled([acceptedServing, dialedServing]),
			5_000,
			"both serve loops end",
		);
		return { outcome };
	} finally {
		await dialer.close().catch(() => {});
		await exporter.close().catch(() => {});
	}
}

Deno.test("serve reports a transport close that fails after the core closed the session", async () => {
	const failure = new Error("close sentinel");
	const { outcome } = await serveUntilPartnerAborts((close) => {
		close();
		throw failure;
	});
	assert(outcome.status === "rejected" && outcome.reason === failure, "serve resolved over a failed transport close");
});

Deno.test("serve resolves when the transport close succeeds after the core closed the session", async () => {
	const { outcome } = await serveUntilPartnerAborts((close) => close());
	assert(outcome.status === "fulfilled", "serve rejected over a clean transport close");
});

Deno.test("a read that fails under a finishing close is its result exactly while output is unwritten", async () => {
	for (const waiting of [false, true]) {
		const whole = await failReadUnderClose("finish", waiting, null);
		assert(whole.closed.status === "fulfilled", `waiting=${waiting}: a close with nothing unwritten failed`);
		// Losing a frame that only releases, or the final abort, costs the partner nothing.
		const output = whole.owed;
		assert(output > 0, `waiting=${waiting}: the close owed no output`);
		let failed = 0;
		// Go on past the last write, through the turns that settle the close.
		for (let turns = 0, clean = 0; clean < 10; turns++) {
			const { written, closed, lost } = await failReadUnderClose("finish", waiting, turns);
			const at = `waiting=${waiting} turn=${turns}: ${written} of ${output} writes`;
			if (written < output) {
				assert(closed.status === "rejected", `${at}: the close hid the failed read`);
				assert(closed.reason === lost, `${at}: ${closed.reason}`);
				failed++;
			} else {
				assert(closed.status === "fulfilled", `${at}: the close reported a read that lost nothing`);
				clean++;
			}
		}
		assert(failed > output, `waiting=${waiting}: only ${failed} turns had output to write`);
	}
});

Deno.test("a session this side abandons loses no output, even a frame it was writing", async () => {
	await withRig(async (rig) => {
		const { accepted, acceptSide, dialed } = rig;
		const write = acceptSide.write;
		let replies = 0;
		acceptSide.write = (data) => {
			const text = new TextDecoder().decode(data);
			if (text.includes("op:deliver")) replies++;
			// Only the second reply is left to take, and taking it runs the release.
			if (text.includes("op:gc-exports") && replies === 1) {
				accepted.host.parkRelease(() => void accepted.closeTransport());
			}
			return write(data);
		};
		accepted.host.publish("last", () => null);
		deliverTogether(rig, "last");
		const fetched = outcome(Promise.all([dialed.fetch("service"), dialed.fetch("last")]).then(() => {}));
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(replies === 1, `the abandoned session wrote ${replies} replies`);
		assert(served.status === "fulfilled", "serve reported output this side gave up");
		await within(fetched, 2_000, "the unanswered fetch");
	});
});

Deno.test("a read that fails under a cancelling close is never its result", async () => {
	for (let turns = 0; turns < 60; turns++) {
		const { closed } = await failReadUnderClose("cancel", false, turns);
		assert(closed.status === "fulfilled", `turn ${turns}: the close reported the read`);
	}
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
			if (owes || breaks) {
				const cause = breaks ? broken : lost;
				assert(served.status === "rejected" && served.reason === cause, `${at}: serve hid ${cause}`);
			} else assert(served.status === "fulfilled", `${at}: serve reported the failed read`);
			const closed = await within(closing, 2_000, `close: ${at}`);
			assert(closed.status === "fulfilled" || closed.reason !== lost || owes, `${at}: close reported the read`);
			// best-effort: the partner may still be writing to the channel that closed.
			await outcome(dialed.close());
			await within(Promise.all([fetched, asked]), 2_000, "the calls the close cut short");
		});
	}
});
