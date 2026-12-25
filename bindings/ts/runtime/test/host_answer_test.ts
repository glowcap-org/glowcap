// What this binding does with an answer a real Host gives rarely or never.
import {
	CLOSED,
	DESIGNATOR_SCHEME_ADDRESS,
	DESIGNATOR_SCHEME_KEY,
	HOST_MEMORY_RETRY_MS,
	INTERNAL,
	INVALID_ARGUMENT,
	NULL_POINTER,
	OK,
	SESSION,
	SESSION_END_CLEAN,
	SESSION_END_SESSION,
	SESSION_END_TRANSPORT_DISCARDED,
	TRANSPORT_ABANDONED,
	TRANSPORT_ENDED,
	TRANSPORT_READ_FAILED,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { Context } from "../context.ts";
import { DriverLoop } from "../driver_loop.ts";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { ffi, type Ptr, type Symbols } from "../internal/ffi/runtime.ts";
import { L } from "../internal/layout.ts";
import { bareLocator } from "../locator.ts";
import { type Channel, Session } from "../session.ts";
import { Connector } from "../transport.ts";
import { refFromId } from "../value.ts";
import { assert, assertDeepEquals, assertEquals, assertRejects } from "../../test/assert.ts";
import { real, replacing, type Report, reporting } from "../../test/host_calls.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import { deliverTogether, endBehind, outcome, StarvingAllocator, withRig } from "../../test/ending_rig.ts";

Deno.test("each session reports the end of its transport once", async () => {
	for (const how of ["ended", "read failed", "closed"] as const) {
		await withRig(async (rig) => {
			const { accepted, acceptSide, dialed, dialSide } = rig;
			const read = Promise.withResolvers<never>();
			accepted.host.publish("last", () => null);
			if (how === "read failed") deliverTogether(rig, "last", () => acceptSide.read = () => read.promise);
			await dialed.fetch("last");
			await new Promise((resolve) => setTimeout(resolve, 1));
			const session = accepted.raw;
			const reports: Report[] = [];
			await replacing(reporting(reports, SESSION_END_CLEAN), async () => {
				if (how === "ended") dialSide.endWrites();
				if (how === "read failed") read.reject(new Error("the read failed"));
				if (how === "closed") await accepted.closeTransport();
				const served = await within(rig.acceptedServing, 2_000, how);
				assert(served.status === "fulfilled", `${how}: a clean end failed serve`);
			});
			const expected = {
				ended: TRANSPORT_ENDED,
				"read failed": TRANSPORT_READ_FAILED,
				closed: TRANSPORT_ABANDONED,
			};
			const own = reports.filter((report) => report.session === session);
			assertDeepEquals(own.map((report) => report.end), [expected[how]]);
		});
	}
});

Deno.test("a handshake whose read fails reports the failed read once", async () => {
	const lost = new Error("the read failed");
	const channel: Channel = {
		read: () => Promise.reject(lost),
		write: () => Promise.resolve(),
		close() {},
	};
	const host = new Host();
	const reports: Report[] = [];
	await replacing(reporting(reports, SESSION_END_CLEAN), async () => {
		const dialing = () =>
			Session.establishDialedLocator(host, bareLocator("tcp", "127.0.0.1:9"), channel, 1_000, null);
		assertEquals(await assertRejects(dialing), lost);
	});
	assertDeepEquals(reports.map((report) => report.end), [TRANSPORT_READ_FAILED]);
	assertEquals(secondaryFailures(lost).length, 0);
	await host.close();
});

Deno.test("an end the Host does not explain is an internal failure", async () => {
	const answers = [
		[SESSION_END_SESSION, "named no failure"],
		[SESSION_END_TRANSPORT_DISCARDED, "named no failure"],
		[99, "unknown session end 99"],
	] as const;
	for (const [answer, expected] of answers) {
		await withRig(async (rig) => {
			const calls = { ...reporting([], answer), glowcap_host_session_last_abort: () => WOULD_BLOCK };
			await replacing(calls, async () => {
				rig.dialSide.endWrites();
				const served = await within(rig.acceptedServing, 2_000, `answer ${answer}`);
				assert(served.status === "rejected", `answer ${answer} ended serve clean`);
				assert(served.reason instanceof GlowcapError && served.reason.code === INTERNAL, String(served.reason));
				assert(served.reason.message.includes(expected), served.reason.message);
				// best-effort: the dialing side reads the same answer.
				await rig.dialedServing;
			});
		});
	}
});

Deno.test("a release refused for want of memory on an idle driver loop is made again", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const spawned = host.spawn(() => null);
	const { id } = spawned;
	let refused = 0;
	try {
		await withVirtualClock(async () => {
			const calls = { glowcap_host_ref_release: () => (refused++, INTERNAL) };
			host.discardGcArgument(spawned);
			await replacing(calls, () => Promise.resolve(host.drainGc()));
			assert(refused > 0, "the release never ran");
			await new Promise((resolve) => setTimeout(resolve, 2 * HOST_MEMORY_RETRY_MS));
		});
		await assertRejects(async () => await host.retain(refFromId(id)), "UnknownCapability");
		assertEquals(host.takeFailures().length, 0);
	} finally {
		await loop.close();
	}
});

Deno.test("a kept release is made again at the interval and holds nothing else back", async () => {
	for (const refusal of [INTERNAL, WOULD_BLOCK]) {
		const host = new Host();
		const spawned = host.spawn(() => null);
		const heard: unknown[] = [];
		const inbox = host.spawn((_verb, args) => {
			heard.push(args[0]);
			return null;
		});
		const refusedAt: number[] = [];
		const calls = { glowcap_host_ref_release: () => (refusedAt.push(performance.now()), refusal) };
		const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
		await withVirtualClock(async () => {
			await replacing(calls, async () => {
				host.discardGcArgument(spawned);
				await wait(1);
				assertEquals(refusedAt.length, 1);
				for (let tick = 0; tick < 8 && refusedAt.length < 5; tick++) await wait(HOST_MEMORY_RETRY_MS);
				assert(refusedAt.length >= 5, "the kept release was not made again");
				const gaps = refusedAt.slice(1).map((at, index) => at - refusedAt[index]);
				assert(gaps.every((gap) => gap > HOST_MEMORY_RETRY_MS - 1), `tries ran ${Math.min(...gaps)} ms apart`);
				assert(!host.drainPending && host.drainRetry === null, "a kept release paused the Host's drains");
				host.tell(inbox, "hear", [refusal]);
				await wait(1);
				assertEquals(heard.length, 1);
				await host.close();
				const last = refusedAt.length;
				for (let tick = 0; tick < 3; tick++) await wait(HOST_MEMORY_RETRY_MS);
				assertEquals(refusedAt.length, last);
			});
		});
		assertEquals(host.takeFailures().length, 0);
	}
});

/** Open a sealed session whose dialing Host has no memory for the next take
 * once `starve` is called, and give `check` both sides. */
async function withSealedPair(
	starvesHello: boolean,
	check: (pair: {
		readonly dialed: Session;
		readonly accepted: Session;
		readonly refused: number[];
		starve(): void;
	}) => Promise<void>,
): Promise<void> {
	const allocator = new StarvingAllocator();
	using context = Context.withAllocator(allocator);
	const dialer = new Host(undefined, { context });
	const accepter = new Host();
	const refused: number[] = [];
	let armed = starvesHello;
	let target: Ptr | null = null;
	const starvingTake = (session: Ptr, ...rest: unknown[]) => {
		target ??= session;
		allocator.starving = armed && session === target;
		const result = real.glowcap_host_session_take_packet(session, ...rest);
		if (allocator.starving && result !== WOULD_BLOCK) {
			refused.push(result);
			armed = false;
		}
		allocator.starving = false;
		return result;
	};
	try {
		await replacing({ glowcap_host_session_take_packet: starvingTake }, async () => {
			// No handshake budget: a virtual clock would spend it before the retry.
			const designator = accepter.sealedDesignator();
			accepter.setAdvertisedLocator(bareLocator("noise-tcp", designator));
			dialer.setAdvertisedLocator(bareLocator("noise-tcp", dialer.sealedDesignator()));
			const [dialSide, acceptSide] = channelPair(1 << 16);
			const [dialed, accepted] = await Promise.all([
				Session.establishDialedLocator(dialer, bareLocator("noise-tcp", designator), dialSide, null, null),
				Session.establishAccepted(accepter, {
					transport: "noise-tcp",
					designatorScheme: DESIGNATOR_SCHEME_KEY,
					serverDesignator: designator,
					channel: acceptSide,
					verifiedChannelKey: null,
				}, null),
			]);
			await check({ dialed, accepted, refused, starve: () => armed = true });
		});
	} finally {
		// best-effort: the test already asserted each session's own outcome.
		await dialer.close().catch(() => {});
		await accepter.close().catch(() => {});
	}
}

Deno.test("a take with no memory for a sealed hello is made again", async () => {
	await withVirtualClock(async () => {
		await withSealedPair(true, async ({ dialed, accepted, refused }) => {
			assertDeepEquals(refused, [INTERNAL]);
			accepted.host.publish("name", () => null);
			const served = [outcome(dialed.serve()), outcome(accepted.serve())];
			await within(dialed.fetch("name"), 2_000, "a call on the opened session");
			assertEquals(dialed.host.takeFailures().length, 0);
			await dialed.close();
			await within(Promise.all(served), 2_000, "serve");
		});
	});
});

Deno.test("a frame the Host could not seal ends the session with the Host's failure", async () => {
	await withSealedPair(false, async ({ dialed, accepted, refused, starve }) => {
		const serving = [outcome(dialed.serve()), outcome(accepted.serve())];
		await new Promise((resolve) => setTimeout(resolve, 1));
		starve();
		const fetched = outcome(dialed.fetch("name").then(() => {}));
		const served = await within(serving[0], 2_000, "serve");
		assertDeepEquals(refused, [INTERNAL]);
		assert(served.status === "rejected" && served.reason instanceof GlowcapError, "the lost frame went unreported");
		assertEquals(served.reason.code, SESSION);
		assertEquals(served.reason.abort?.errorName, "OutOfMemory");
		assertEquals(secondaryFailures(served.reason).length, 0);
		const closed = await within(outcome(dialed.close()), 2_000, "close");
		assert(closed.status === "rejected" && closed.reason === served.reason, "close hid the lost frame");
		await within(fetched, 2_000, "the call the lost frame carried");
	});
});

Deno.test("a take the Host refuses is the session's failure, and no write failed", async () => {
	await withRig(async (rig) => {
		const { accepted, dialed } = rig;
		const session = accepted.raw;
		const reports: Report[] = [];
		const calls = {
			...reporting(reports, SESSION_END_CLEAN),
			glowcap_host_session_take_packet: () => INVALID_ARGUMENT,
		};
		await replacing(calls, async () => {
			const fetched = outcome(accepted.fetch("name").then(() => {}));
			const served = await within(rig.acceptedServing, 2_000, "serve");
			assert(served.status === "rejected" && served.reason instanceof GlowcapError, "the refusal was lost");
			assertEquals(served.reason.code, INVALID_ARGUMENT);
			const own = reports.filter((report) => report.session === session);
			assertDeepEquals(own.map((report) => report.end), [TRANSPORT_ABANDONED]);
			// best-effort: the replaced take refuses this side too.
			await outcome(dialed.close());
			await within(fetched, 2_000, "the call the refused take carried");
		});
	});
});

/** A Host whose every dial fails before it opens a channel. */
function unreachableHost(): Host {
	const host = new Host();
	host.installConnectors([new Connector(["tcp"], () => Promise.reject(new Error("unreachable")))]);
	return host;
}

Deno.test("a dial report refused for want of memory is made again at the interval", async () => {
	const host = unreachableHost();
	const refusedAt: number[] = [];
	const calls: Symbols = {
		glowcap_host_dial_failed(...report: unknown[]) {
			if (refusedAt.length < 3) return refusedAt.push(performance.now()), INTERNAL;
			return real.glowcap_host_dial_failed(...report);
		},
	};
	try {
		await withVirtualClock(async () => {
			await replacing(calls, async () => {
				const fetched = outcome(host.fetchAt(bareLocator("tcp", "127.0.0.1:9"), "name").then(() => {}));
				const settled = await within(fetched, 2_000, "the fetch whose dial failed");
				assert(settled.status === "rejected", "the failed dial settled its fetch");
			});
		});
		assertEquals(refusedAt.length, 3);
		const gaps = refusedAt.slice(1).map((at, index) => at - refusedAt[index]);
		assert(gaps.every((gap) => gap > HOST_MEMORY_RETRY_MS - 1), `tries ran ${Math.min(...gaps)} ms apart`);
		assertEquals(host.takeFailures().length, 0);
	} finally {
		await host.close();
	}
});

Deno.test("a cancelled dial drops the retry of its report", async () => {
	const host = unreachableHost();
	const refused = Promise.withResolvers<void>();
	let reports = 0;
	const calls = { glowcap_host_dial_failed: () => (reports++, refused.resolve(), INTERNAL) };
	await replacing(calls, async () => {
		const fetched = outcome(host.fetchAt(bareLocator("tcp", "127.0.0.1:9"), "name").then(() => {}));
		await within(refused.promise, 2_000, "the refused report");
		await within(host.close(), HOST_MEMORY_RETRY_MS / 2, "Host close beside the waiting report");
		assertEquals((await within(fetched, 2_000, "the fetch of a closed Host")).status, "rejected");
	});
	assertEquals(reports, 1);
});

Deno.test("a pending dial the Host refuses to open closes its channel and fails the dial", async () => {
	for (const refusal of [INTERNAL, INVALID_ARGUMENT]) {
		const [channel] = channelPair(1 << 16);
		let closes = 0;
		const closeChannel = channel.close;
		channel.close = () => {
			closes++;
			return closeChannel();
		};
		const host = new Host();
		host.installConnectors([
			new Connector(
				["tcp"],
				(owner, locator, request) =>
					Session.establishDialedLocator(owner, locator, channel, 1_000, null, request),
			),
		]);
		try {
			await replacing({ glowcap_host_session_open_pending_dial: () => refusal }, async () => {
				const fetched = outcome(host.fetchAt(bareLocator("tcp", "127.0.0.1:9"), "name").then(() => {}));
				const settled = await within(fetched, 2_000, "the fetch whose dial was refused");
				assert(settled.status === "rejected", "the refused dial settled its fetch");
			});
			assertEquals(closes, 1);
		} finally {
			await host.close();
		}
	}
});

/** Refuse the first three feeds `fed` accepts with `refusal`, and note when. */
function refusingFeeds(refusal: number, refusedAt: number[], fed: (session: Ptr) => boolean): Symbols {
	return {
		glowcap_host_session_feed_packet(session: Ptr, ...packet: unknown[]) {
			if (fed(session) && refusedAt.length < 3) return refusedAt.push(performance.now()), refusal;
			return real.glowcap_host_session_feed_packet(session, ...packet);
		},
	};
}

function assertTriedAtInterval(refusedAt: readonly number[]): void {
	assertEquals(refusedAt.length, 3);
	const gaps = refusedAt.slice(1).map((at, index) => at - refusedAt[index]);
	assert(gaps.every((gap) => gap > HOST_MEMORY_RETRY_MS - 1), `tries ran ${Math.min(...gaps)} ms apart`);
}

Deno.test("a feed refused under pressure is made again before the next read, and the stream's end waits", async () => {
	for (const refusal of [WOULD_BLOCK, INTERNAL]) {
		await withRig(async (rig) => {
			const { accepted, acceptSide, dialed, dialSide } = rig;
			const session = accepted.raw;
			// The opening calls have left the stream before the count starts.
			await new Promise((resolve) => setTimeout(resolve, 1));
			let sent = 0;
			let taken = 0;
			const takenAtRead: number[] = [];
			const takenAtEnd: number[] = [];
			const { read } = acceptSide;
			acceptSide.read = () => {
				takenAtRead.push(taken);
				return read();
			};
			const { write } = dialSide;
			dialSide.write = (data) => {
				sent += data.length;
				return write(data);
			};
			const refusedAt: number[] = [];
			const refusing = refusingFeeds(refusal, refusedAt, (fed) => fed === session);
			const calls: Symbols = {
				glowcap_host_session_feed_packet(fed: Ptr, bytes: Uint8Array, length: bigint) {
					const result = refusing.glowcap_host_session_feed_packet(fed, bytes, length);
					if (fed === session && result === OK) taken += Number(length);
					return result;
				},
				glowcap_host_session_transport_closed(ended: Ptr, ...report: unknown[]) {
					if (ended === session && report[2] === TRANSPORT_ENDED) takenAtEnd.push(taken);
					return real.glowcap_host_session_transport_closed(ended, ...report);
				},
			};
			accepted.host.publish("name", () => null);
			await withVirtualClock(async () => {
				await replacing(calls, async () => {
					endBehind(rig, "name");
					await within(dialed.fetch("name"), 2_000, "the fetch behind the refused feed");
					const served = await within(rig.acceptedServing, 2_000, "serve past the partner's end");
					assertEquals(served.status, "fulfilled");
				});
			});
			if (refusal === INTERNAL) assertTriedAtInterval(refusedAt);
			else assertEquals(refusedAt.length, 3);
			assert(sent > 0, "the call never left");
			assertDeepEquals(takenAtRead, [sent]);
			assertDeepEquals(takenAtEnd, [sent]);
			assertEquals(accepted.host.takeFailures().length, 0);
		});
	}
});

Deno.test("a hello the Host has no memory to take is fed again", async () => {
	const accepter = new Host();
	const dialer = new Host();
	const [dialSide, acceptSide] = channelPair(1 << 16);
	const refusedAt: number[] = [];
	try {
		await withVirtualClock(async () => {
			await replacing(refusingFeeds(INTERNAL, refusedAt, () => true), async () => {
				// No handshake budget: a virtual clock would spend it before the retry.
				const opening = Promise.all([
					Session.establishDialedLocator(dialer, bareLocator("tcp", "127.0.0.1:9"), dialSide, null, null),
					Session.establishAccepted(accepter, {
						transport: "tcp",
						designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
						serverDesignator: "127.0.0.1:9",
						channel: acceptSide,
						verifiedChannelKey: null,
					}, null),
				]);
				await within(opening, 2_000, "the handshake behind the refused hello");
			});
		});
		assertEquals(refusedAt.length, 3);
		assertEquals(dialer.takeFailures().length + accepter.takeFailures().length, 0);
	} finally {
		await dialer.close();
		await accepter.close();
	}
});

Deno.test("held input the Host has no memory to resume waits for the next try", async () => {
	const refusedAt: number[] = [];
	const calls: Symbols = {
		glowcap_host_session_resume_feed(session: Ptr) {
			if (refusedAt.length < 3) return refusedAt.push(performance.now()), INTERNAL;
			return real.glowcap_host_session_resume_feed(session);
		},
	};
	await withVirtualClock(async () => {
		await replacing(calls, () =>
			withRig(async ({ dialed }) => {
				await dialed.close();
			}));
	});
	assertEquals(refusedAt.length, 3);
});

Deno.test("a refused resume leaves the session's failure to the transport report", async () => {
	const named = new TextEncoder().encode("MalformedFrame");
	const reports: Report[] = [];
	const calls: Symbols = {
		...reporting(reports, SESSION_END_SESSION),
		glowcap_host_session_resume_feed: () => CLOSED,
		glowcap_host_session_last_abort(_session: Ptr, out: Uint8Array) {
			const record = new DataView(out.buffer, out.byteOffset);
			L.setPtr(record, L.LAST_ABORT_ERROR_NAME_OFF, ffi.pointerOf(named));
			L.setUsize(record, L.LAST_ABORT_ERROR_NAME_LEN_OFF, named.length);
			return OK;
		},
	};
	await withSealedPair(false, async ({ dialed, accepted }) => {
		await replacing(calls, async () => {
			const served = await within(outcome(dialed.serve()), 2_000, "serve");
			assert(served.status === "rejected" && served.reason instanceof GlowcapError, "the end was lost");
			assertEquals(served.reason.code, SESSION);
			assertEquals(served.reason.abort?.errorName, "MalformedFrame");
		});
		assertDeepEquals(reports.map((report) => report.end), [TRANSPORT_ABANDONED]);
		await within(outcome(accepted.serve()), 2_000, "the partner's serve");
	});
});

Deno.test("a close ends the wait to feed a chunk again", async () => {
	for (const closes of ["session", "host"] as const) {
		await withRig(async ({ accepted, acceptedServing, dialed }) => {
			const session = accepted.raw;
			const refused = Promise.withResolvers<void>();
			let feeds = 0;
			const calls: Symbols = {
				glowcap_host_session_feed_packet(fed: Ptr, ...packet: unknown[]) {
					if (fed !== session) return real.glowcap_host_session_feed_packet(fed, ...packet);
					feeds++;
					refused.resolve();
					return INTERNAL;
				},
			};
			await replacing(calls, async () => {
				const fetched = outcome(dialed.fetch("name").then(() => {}));
				await within(refused.promise, 2_000, "the refused feed");
				const closing = closes === "session" ? accepted.close() : accepted.host.close();
				await within(closing, HOST_MEMORY_RETRY_MS / 2, `the ${closes} close beside the waiting chunk`);
				assertEquals((await within(acceptedServing, 2_000, "serve")).status, "fulfilled");
				await within(fetched, 2_000, "the call the closed session never took");
			});
			assertEquals(feeds, 1);
		});
	}
});

Deno.test("a feed that failed the session is not made again", async () => {
	await withRig(async ({ accepted, acceptedServing, dialed }) => {
		const session = accepted.raw;
		const reports: Report[] = [];
		let feeds = 0;
		const calls: Symbols = {
			...reporting(reports, SESSION_END_SESSION),
			glowcap_host_session_feed_packet(fed: Ptr, ...packet: unknown[]) {
				if (fed !== session) return real.glowcap_host_session_feed_packet(fed, ...packet);
				feeds++;
				return INTERNAL;
			},
			glowcap_host_session_last_abort: () => OK,
		};
		await replacing(calls, async () => {
			const fetched = outcome(dialed.fetch("name").then(() => {}));
			const served = await within(acceptedServing, 2_000, "serve");
			assert(served.status === "rejected" && served.reason instanceof GlowcapError, "the refusal was lost");
			assertEquals(served.reason.code, SESSION);
			assertEquals(feeds, 1);
			const own = reports.filter((report) => report.session === session);
			assertDeepEquals(own.map((report) => report.end), [TRANSPORT_ABANDONED]);
			await within(fetched, 2_000, "the call the failed session never answered");
		});
	});
});

/** Refuse every feed of `session`, and read no lifecycle for it. */
function refusingEveryFeed(session: Ptr, refusal: number, reports: Report[], asked: { lifecycles: number }): Symbols {
	return {
		glowcap_host_session_transport_closed(ended: Ptr, ...report: unknown[]) {
			if (ended === session) reports.push({ session, end: Number(report[2]) });
			return real.glowcap_host_session_transport_closed(ended, ...report);
		},
		glowcap_host_session_feed_packet(fed: Ptr, ...packet: unknown[]) {
			return fed === session ? refusal : real.glowcap_host_session_feed_packet(fed, ...packet);
		},
		glowcap_host_session_lifecycle_state(state: Ptr, ...out: unknown[]) {
			if (state === session) asked.lifecycles++;
			return real.glowcap_host_session_lifecycle_state(state, ...out);
		},
	};
}

Deno.test("a refused feed ends the reading, and only a misused call is a failure of its own", async () => {
	for (const refusal of [CLOSED, INVALID_ARGUMENT, NULL_POINTER]) {
		await withRig(async ({ accepted, acceptedServing, dialed }) => {
			const reports: Report[] = [];
			const asked = { lifecycles: 0 };
			await replacing(refusingEveryFeed(accepted.raw, refusal, reports, asked), async () => {
				const fetched = outcome(dialed.fetch("name").then(() => {}));
				const served = await within(acceptedServing, 2_000, `serve past the refusal ${refusal}`);
				if (refusal === CLOSED) assertEquals(served.status, "fulfilled");
				else {
					assert(
						served.status === "rejected" && served.reason instanceof GlowcapError,
						"the misuse was lost",
					);
					assertEquals(served.reason.code, refusal);
					assertEquals(secondaryFailures(served.reason).length, 0);
				}
				await within(fetched, 2_000, "the call the refused feed carried");
			});
			assertDeepEquals(reports.map((report) => report.end), [TRANSPORT_ABANDONED]);
			assertEquals(asked.lifecycles, 0);
		});
	}
});

Deno.test("a partner abort the Host cannot read is the Host's failure, recorded once", async () => {
	for (const closes of ["session", "host"] as const) {
		await withRig(async ({ accepted, acceptedServing }) => {
			const { host } = accepted;
			await replacing({ glowcap_host_session_partner_abort: () => INTERNAL }, async () => {
				await (closes === "session" ? accepted.close() : host.close());
			});
			assertEquals((await within(acceptedServing, 2_000, "serve")).status, "fulfilled");
			assertDeepEquals(host.takeFailures().map((failure) => failure.operation), ["host.release"]);
			if (closes === "session") host.spawn(() => null);
			await host.close();
		});
	}
});

Deno.test("a session a handoff dialed fails on the Host's list, and fails no other call", async () => {
	const lost = new Error("the read failed");
	const exporter = new Host();
	exporter.publish("name", () => null);
	const [dialSide, acceptSide] = channelPair(1 << 16);
	const reading = Promise.withResolvers<never>();
	const { read } = dialSide;
	dialSide.read = () => Promise.race([read(), reading.promise]);
	const host = new Host();
	host.installConnectors([
		new Connector(["tcp"], async (owner, locator, request) => {
			const accepting = Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: "127.0.0.1:9",
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 1_000);
			const dialing = Session.establishDialedLocator(owner, locator, dialSide, 1_000, null, request);
			// best-effort: losing the dialed side also ends this one.
			void accepting.then((session) => outcome(session.serve()));
			return await dialing;
		}),
	]);
	try {
		await within(host.fetchAt(bareLocator("tcp", "127.0.0.1:9"), "name"), 2_000, "the fetch that dialed");
		reading.reject(lost);
		await new Promise((resolve) => setTimeout(resolve, 5));
		host.spawn(() => null);
		const failures = host.takeFailures();
		assertDeepEquals(failures.map((failure) => failure.operation), ["host.action"]);
		assert(failures[0].primaryMessage.includes(lost.message), failures[0].primaryMessage);
	} finally {
		await within(host.close(), 2_000, "the close of the Host that dialed");
		await exporter.close();
	}
});
