import {
	CLOSED,
	DRIVER_EVENT_COMPLETION,
	DRIVER_EVENT_SESSION_CLOSED,
	HOST_ACTION_NEED_GIFT_ID,
	INTERNAL,
	IO,
	LIFECYCLE_CLOSED,
	LIFECYCLE_TERMINATING,
	OK,
	TIMEOUT,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { DriverListener, DriverLoop } from "../driver_loop.ts";
import { Parker } from "../driver_loop/parker.ts";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { closeDriverListener, driverRelease } from "../internal/driver_failure.ts";
import { decodeDriverEvent } from "../internal/driver_event.ts";
import { ffi, NULL, type Ptr } from "../internal/ffi/runtime.ts";
import { L } from "../internal/layout.ts";
import { DriverServer } from "../internal/server.ts";
import { Runtime } from "../runtime.ts";
import { Ref } from "../value.ts";
import type { Session } from "../session.ts";
import * as tcp from "../../tcp/mod.ts";
import { assert, assertEquals, assertRejects, rejects } from "../../test/assert.ts";
import { within, withVirtualClock } from "../../test/channel_pair.ts";
import { real, replacing } from "../../test/host_calls.ts";
import { outcome } from "../../test/ending_rig.ts";

Deno.test("pending stop requires an empty record and a bad record cannot change release ownership", async () => {
	let corrupt = false;
	let status: number = OK;
	function fill(out: Uint8Array): void {
		if (corrupt) new DataView(out.buffer, out.byteOffset).setUint32(L.DRIVER_FAILURE_SECONDARY_COUNT_OFF, 1, true);
	}
	await replacing({
		glowcap_driver_listener_close(_handle: Ptr, _listener: bigint, out: Uint8Array) {
			fill(out);
			return WOULD_BLOCK;
		},
		glowcap_driver_release(_handle: Ptr, out: Uint8Array) {
			fill(out);
			return status;
		},
	}, () => {
		assertEquals(closeDriverListener(NULL, 1n), false);
		corrupt = true;
		const error = rejects(() => closeDriverListener(NULL, 1n), "failure data");
		assert(error instanceof GlowcapError && error.code === INTERNAL);
		for (status of [OK, IO, -IO]) {
			const outcome = driverRelease("driver release", NULL);
			assertEquals(outcome.consumed, status >= 0);
			assertEquals(outcome.error?.code, INTERNAL);
		}
	});
});

// Keep the listener's own close state. Only the two driver calls are simulated.
async function ownedServer(loop: DriverLoop, close: () => Promise<void>): Promise<DriverServer> {
	loop.listen = () => Promise.resolve(1n);
	loop.closeListener = close;
	const listener = await DriverListener.open(loop, "test", "test");
	return new DriverServer({ listener, ownedLoop: loop });
}

Deno.test("a server retiring a failed loop latches the refusal it does not wait for", async () => {
	// A server requests its owned loop's retirement without waiting for it, so
	// the loop's refusal has no caller. It must land in the Host's callerless
	// journal, not become an unhandled rejection that kills the process.
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const server = await ownedServer(loop, () => Promise.resolve());
	const failure = new GlowcapError(INTERNAL, "driver loop failed");
	loop.stepNow = () => {
		throw failure;
	};
	loop.scheduleStep();
	await new Promise((resolve) => setTimeout(resolve, 0));
	await server.close();
	await new Promise((resolve) => setTimeout(resolve, 0));
	const retained = host.takeFailures();
	assert(
		retained.length === 1 && retained[0].operation === "driver-server.loop.retire",
		`the refusal was not latched: ${JSON.stringify(retained.map((f) => f.operation))}`,
	);
	assert(retained[0].primaryMessage === failure.message, "the latched failure is not the loop's");
});

Deno.test("a failed listener stop still requests retirement and a later close retries a refusal", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const stop = new GlowcapError(IO, "listener stop failed");
	const refusal = new GlowcapError(INTERNAL, "retirement refused");
	const server = await ownedServer(loop, () => Promise.reject(stop));
	const retire = loop.requestClose.bind(loop);
	let attempts = 0;
	loop.requestClose = () => {
		if (++attempts === 1) throw refusal;
		return retire();
	};
	try {
		assertEquals(await assertRejects(() => server.close()), stop);
		assertEquals(secondaryFailures(stop)[0], refusal);
		assertEquals(await assertRejects(() => server.close()), stop);
		assertEquals(await assertRejects(() => server.close()), stop);
		assertEquals(attempts, 2);
	} finally {
		await loop.close();
	}
});

Deno.test("iterator shutdown retires the loop after a failed stop without waiting for a yielded session", async () => {
	const server = await tcp.listen("127.0.0.1", 0);
	const host = server.host;
	const loop = host.driverLoop;
	assert(loop instanceof DriverLoop);
	const runtime = await Runtime.open({ providers: [tcp.provider({ profiles: [tcp.plain] })] });
	try {
		host.publish("name", () => null);
		const iterator = server[Symbol.asyncIterator]();
		const accepting = iterator.next();
		const client = await runtime.connect(tcp.locator("127.0.0.1", server.port));
		const incoming = await accepting;
		assert(!incoming.done);
		const stop = new GlowcapError(IO, "listener stop failed");
		let retirement: Promise<void> | undefined;
		const retire = loop.requestClose.bind(loop);
		loop.requestClose = () => retirement = retire();
		await replacing({
			glowcap_driver_listener_close(handle: Ptr, listener: bigint, out: Uint8Array) {
				assertEquals(real.glowcap_driver_listener_close(handle, listener, out), OK);
				throw stop;
			},
		}, async () => {
			assertEquals(
				await assertRejects(() => within(iterator.return(undefined), 2_000, "iterator shutdown")),
				stop,
			);
		});
		assert(retirement != null && !host.released, "the loop must retire after the accepted session closes");
		const serving = outcome(incoming.value.serve());
		const clientServing = outcome(client.serve());
		const ref = await within(client.fetch("name"), 2_000, "fetch after listener stop");
		client.release(ref);
		await incoming.value.close();
		await client.close();
		for (const result of await Promise.all([serving, clientServing])) assertEquals(result.status, "fulfilled");
		await within(retirement, 2_000, "loop retirement");
		assert(host.released);
	} finally {
		await runtime.close();
		await loop.close();
	}
});

/** The parker's own wake pipe, for a libc that opens no descriptor. */
const quietPipe = { pipe: () => 0, read: () => 1n, write: () => 1n };

/** Park one fake loop over a libc whose `poll` answers from `results`, then
 * `-1` for good. The loop asks to leave after `steps` steps. */
async function parkOver(results: number[], steps: number) {
	const seen = { polls: 0, steps: 0, failures: [] as unknown[] };
	const parker = new Parker(() => ({
		dup: () => 42,
		poll: (set) => {
			const n = results[seen.polls++] ?? -1;
			if (set && n > 0) new DataView(set.buffer).setInt16(6, 1, true);
			return Promise.resolve(n);
		},
		close: () => 0,
		...quietPipe,
	}));
	await parker.join(
		{ parkWantsExit: () => seen.steps >= steps, stepFromPark: () => void seen.steps++ },
		-1,
		(error) => seen.failures.push(error),
	);
	return seen;
}

Deno.test("one busy loop leaves quiet loops parked until the next sweep", async () => {
	const steps = [0, 0, 0];
	const burst = 64;
	let ready = 0;
	let reads = 0;
	const parker = new Parker(() => ({
		...quietPipe,
		read: () => ++reads === 1 ? -1n : 1n,
		dup: (fd) => fd,
		close: () => 0,
		poll: async (set, count, timeout) => {
			if (!set) throw new Error("missing poll set");
			// The join pipe wakes the single-loop poll. The middle loop then
			// stays ready even as the fallback deadline passes.
			new DataView(set.buffer).setInt16(8 + 6, 1, true);
			if (count === 4n && ++ready > burst) {
				await new Promise((resolve) => setTimeout(resolve, timeout));
			}
			return 1;
		},
	}));
	const failures: unknown[] = [];
	await withVirtualClock(async () => {
		await Promise.all(steps.map((_, index) =>
			parker.join(
				{
					parkWantsExit: () => ready > burst + 1,
					stepFromPark: () => {
						steps[index]++;
					},
				},
				index,
				(failure) => failures.push(failure),
			)
		));
	});
	assert(reads === 2, "an interrupted read must consume the pending wake byte on retry");
	assert(failures.length === 0 && steps.join() === `1,${burst + 1},1`, `steps per loop: ${steps}`);
});

Deno.test("a poll a signal interrupted steps the parked loops and fails none", async () => {
	const seen = await parkOver([-1, -1, 0, -1, 1], 5);
	assert(seen.failures.length === 0, `an interrupted poll failed its loops: ${seen.failures}`);
	assert(seen.steps === 5, `the loop stepped ${seen.steps} times`);
});

Deno.test("a poll that keeps failing gives its loops the failure", async () => {
	const seen = await parkOver([], 1_000);
	assert(seen.failures.length === 1, `the loop saw ${seen.failures.length} failures`);
	assert(seen.failures[0] instanceof GlowcapError, "the failure is not the binding's");
	assert(seen.polls === 9, `the parker polled ${seen.polls} times before giving up`);
});

Deno.test("a loop that joins during the last failing poll is given the failure too", async () => {
	const late: unknown[] = [];
	let polls = 0;
	let joined: Promise<void> | null = null;
	const idle = { parkWantsExit: () => false, stepFromPark: () => {} };
	const parker: Parker = new Parker(() => ({
		dup: () => 42,
		poll: () => {
			if (++polls === 9) joined = parker.join(idle, -1, (error) => late.push(error));
			return Promise.resolve(-1);
		},
		close: () => 0,
		...quietPipe,
	}));
	await parker.join(idle, -1, () => {});
	assert(joined != null, "the second loop never joined");
	await joined;
	assert(late.length === 1, `the late loop saw ${late.length} failures`);
});

Deno.test("a refused wake pipe releases the duplicate and leaves the parker reusable", async () => {
	const closed: number[] = [];
	let attempts = 0;
	const parker = new Parker(() => ({
		...quietPipe,
		dup: () => 42,
		pipe: (out) => {
			if (out == null || ++attempts === 1) return -1;
			new Int32Array(out.buffer, out.byteOffset, 2).set([43, 44]);
			return 0;
		},
		poll: () => Promise.resolve(0),
		close: (fd) => closed.push(fd),
	}));
	const leaving = { parkWantsExit: () => true, stepFromPark: () => {} };
	let refused = false;
	try {
		await parker.join(leaving, 41, () => {});
	} catch (error) {
		refused = error instanceof GlowcapError && error.code === IO;
	}
	assert(refused && closed.join() === "42", "the duplicate escaped failed admission");
	for (let i = 0; i < 2; i++) {
		closed.length = 0;
		await parker.join(leaving, 41, () => {});
		assert(closed.sort().join() === "42,43,44", "the last loop must retire all three descriptors");
	}
});

/** Connect a Runtime to a Host over loopback, and close both afterwards. */
async function withLoopSession(
	check: (session: Session, partner: Session, runtime: Runtime) => Promise<void>,
): Promise<void> {
	const host = new Host();
	host.publish("name", () => null);
	const server = await tcp.listen("127.0.0.1", 0, { host });
	const runtime = await Runtime.open({ providers: [tcp.provider({ profiles: [tcp.plain] })] });
	try {
		const accepting = server[Symbol.asyncIterator]().next();
		const session = await runtime.connect(tcp.locator("127.0.0.1", server.port));
		const incoming = await accepting;
		assert(!incoming.done, "the server accepted no partner");
		await check(session, incoming.value, runtime);
	} finally {
		// best-effort: each test asserted the end of its own session and loop.
		await runtime.close().catch(() => {});
		await server.close();
		await host.close();
	}
}

/** Change each event the driver hands out, with the record under `event`. */
function changingEvents(change: (event: DataView, kind: number) => void) {
	return {
		glowcap_driver_next_event(loop: Ptr, out: Uint8Array) {
			const rc = real.glowcap_driver_next_event(loop, out);
			const event = new DataView(out.buffer, out.byteOffset);
			if (rc === OK) change(event, event.getUint32(L.DRIVER_EVENT_KIND_OFF, true));
			return rc;
		},
	};
}

Deno.test("concurrent session closes share loop steps and keep distinct outcomes", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	let steps = 0;
	let finished = false;
	let stale = 0;
	const step = loop.stepNow;
	loop.stepNow = () => {
		steps++;
	};
	try {
		await replacing({
			glowcap_driver_session_close: () => OK,
			glowcap_driver_session_release: () => OK,
			glowcap_driver_session_lifecycle_state(_loop: Ptr, ptr: Ptr, out: Uint8Array) {
				if (finished && ptr === 2n) stale++;
				new DataView(out.buffer, out.byteOffset).setUint32(
					0,
					finished ? LIFECYCLE_CLOSED : LIFECYCLE_TERMINATING,
					true,
				);
				return finished && ptr === 1n ? TIMEOUT : OK;
			},
		}, async () => {
			const closes = Array.from({ length: 8 }, (_, i) => outcome(loop.closeSession(BigInt(i + 1))));
			loop.ffiSessionRelease(2n);
			finished = true;
			const [first, second, ...rest] = await within(Promise.all(closes), 2000, "concurrent closes");
			assert(
				first.status === "rejected" && first.reason instanceof GlowcapError && first.reason.code === TIMEOUT,
			);
			assertEquals(stale, 0);
			assert(
				second.status === "rejected" && second.reason instanceof GlowcapError && second.reason.code === CLOSED,
			);
			assert(rest.every((result) => result.status === "fulfilled"));
			assertEquals(steps, 2);
		});
	} finally {
		loop.stepNow = step;
		await loop.close();
	}
});

Deno.test("a close step that releases its session never reads the handle again", async () => {
	await withLoopSession(async (session, partner) => {
		const ptr = session.raw;
		let pending = true;
		let released = false;
		let staleReads = 0;
		// Force the close event into the first step after the pending lifecycle
		// read, before a readiness wake or the partner can drive another step.
		await replacing({
			glowcap_driver_step(loop: Ptr, timeout: number) {
				return pending ? OK : real.glowcap_driver_step(loop, timeout);
			},
			glowcap_driver_next_event(loop: Ptr, out: Uint8Array) {
				if (!pending) return real.glowcap_driver_next_event(loop, out);
				pending = false;
				const event = new DataView(out.buffer, out.byteOffset);
				event.setUint32(L.DRIVER_EVENT_KIND_OFF, DRIVER_EVENT_SESSION_CLOSED, true);
				L.setPtr(event, L.DRIVER_EVENT_SESSION_OFF, ptr);
				return OK;
			},
			glowcap_driver_session_lifecycle_state(loop: Ptr, asked: Ptr, out: Uint8Array) {
				if (asked !== ptr) return real.glowcap_driver_session_lifecycle_state(loop, asked, out);
				if (released) staleReads++;
				new DataView(out.buffer, out.byteOffset).setUint32(
					0,
					pending ? LIFECYCLE_TERMINATING : LIFECYCLE_CLOSED,
					true,
				);
				return OK;
			},
			glowcap_driver_session_release(loop: Ptr, asked: Ptr) {
				if (asked === ptr) released = true;
				return real.glowcap_driver_session_release(loop, asked);
			},
		}, async () => {
			await session.close();
			assert(released && staleReads === 0, "close reused the released handle");
		});
		await partner.close();
	});
});

Deno.test("a consumed session release reports its failure and retires the wrapper once", async () => {
	await withLoopSession(async (session, partner, runtime) => {
		const ptr = session.raw;
		let releases = 0;
		await replacing({
			glowcap_driver_session_release(loop: Ptr, asked: Ptr) {
				if (asked !== ptr) return real.glowcap_driver_session_release(loop, asked);
				if (++releases > 1) return INTERNAL;
				const result = real.glowcap_driver_session_release(loop, asked);
				return result === OK ? -IO : result;
			},
		}, async () => {
			await session.close();
			assert(runtime.host.getSession(ptr) == null, "the released session stayed registered");
			await session.close();
			assert(releases === 1, "close repeated the consumed release");
			const failures = runtime.host.takeFailures().filter((f) => f.operation === "driver-loop.session.release");
			assert(failures.length === 1 && failures[0].primaryResult === IO, "the release failure was lost");
		});
		await partner.close();
	});
});

Deno.test("serve and every close share the failure a loop session ended with", async () => {
	for (const ending of ["partner", "close"] as const) {
		await withLoopSession(async (session, partner) => {
			const partnerServing = outcome(partner.serve());
			const serving = outcome(session.serve());
			const name = new TextEncoder().encode("IoFailure");
			const calls = changingEvents((event, kind) => {
				if (kind !== DRIVER_EVENT_SESSION_CLOSED) return;
				event.setInt32(L.DRIVER_EVENT_PRIMARY_RESULT_OFF, IO, true);
				L.setPtr(event, L.DRIVER_EVENT_PRIMARY_NAME_OFF, ffi.pointerOf(name));
				L.setUsize(event, L.DRIVER_EVENT_PRIMARY_NAME_LEN_OFF, name.length);
			});
			await replacing(calls, async () => {
				const ended = ending === "close" ? outcome(session.close()) : outcome(partner.close());
				const served = await within(serving, 2_000, "serve");
				assert(served.status === "rejected" && served.reason.code === IO, "serve hid the failure");
				const first = await within(ended, 2_000, `the ${ending} that ended the session`);
				const later = await within(outcome(session.close()), 2_000, "a later close");
				for (const closed of ending === "close" ? [first, later] : [later]) {
					assert(
						closed.status === "rejected" && closed.reason === served.reason,
						`${ending}: a close was clean`,
					);
				}
			});
			await within(partnerServing, 2_000, "the partner's serve");
		});
	}
});

Deno.test("an event the binding cannot read ends the loop behind the events before it", async () => {
	await withLoopSession(async (session, partner, runtime) => {
		const partnerServing = outcome(partner.serve());
		const serving = outcome(session.serve());
		let completedOn: Ptr | null = null;
		const calls = {
			glowcap_driver_next_event(loop: Ptr, out: Uint8Array) {
				const event = new DataView(out.buffer, out.byteOffset);
				// Both peers use this FFI table. Corrupt only the next record
				// on the loop that actually delivered the completion.
				if (loop === completedOn) {
					completedOn = null;
					event.setUint32(L.DRIVER_EVENT_KIND_OFF, 0xffff, true);
					return OK;
				}
				const rc = real.glowcap_driver_next_event(loop, out);
				if (rc === OK && event.getUint32(L.DRIVER_EVENT_KIND_OFF, true) === DRIVER_EVENT_COMPLETION) {
					completedOn = loop;
				}
				return rc;
			},
		};
		await replacing(calls, async () => {
			const fetched = await within(session.fetch("name"), 2_000, "the fetch whose completion was read");
			assert(fetched instanceof Ref, "the fetch settled without a capability");
		});
		const closed = await within(outcome(runtime.close()), 2_000, "the ended loop's close");
		assert(
			closed.status === "rejected" && String(closed.reason).includes("unknown loop event kind"),
			"the unreadable event did not end the loop",
		);
		const served = await within(serving, 2_000, "serve");
		assert(
			served.status === "rejected" && served.reason === closed.reason,
			"a session of the ended loop was served clean",
		);
		const later = await within(outcome(session.close()), 2_000, "the session's close");
		assert(later.status === "rejected" && later.reason === closed.reason, "the session's close was clean");
		await partner.close();
		await within(partnerServing, 2_000, "the partner's serve");
	});
});

Deno.test("serve and close share a spent grace the close meets first", async () => {
	await withLoopSession(async (session, incoming) => {
		const partner = outcome(incoming.serve());
		const serving = outcome(session.serve());
		const spent = session.raw;
		const calls = {
			glowcap_driver_session_lifecycle_state(loop: Ptr, asked: Ptr, out: Uint8Array) {
				if (asked !== spent) return real.glowcap_driver_session_lifecycle_state(loop, asked, out);
				new DataView(out.buffer).setUint32(0, LIFECYCLE_CLOSED, true);
				return TIMEOUT;
			},
		};
		await replacing(calls, async () => {
			const closed = await within(outcome(session.close({ pending: "finish", graceMs: 1_000 })), 2_000, "close");
			const served = await within(serving, 2_000, "serve");
			assert(closed.status === "rejected" && closed.reason.code === TIMEOUT, "the close hid its spent grace");
			assert(served.status === "rejected" && served.reason === closed.reason, "serve reported another failure");
		});
		await within(partner, 2_000, "the partner's serve");
	});
});

Deno.test("driver completions use the event slice and validate failure records before reading names", () => {
	const bytes = new Uint8Array(L.DRIVER_EVENT_SIZE + 8).subarray(8);
	const event = new DataView(bytes.buffer, bytes.byteOffset);
	event.setUint32(L.DRIVER_EVENT_KIND_OFF, DRIVER_EVENT_COMPLETION, true);
	event.setUint32(L.DRIVER_EVENT_ACTION_OFF + L.HOST_ACTION_KIND_OFF, HOST_ACTION_NEED_GIFT_ID, true);
	event.setBigUint64(L.DRIVER_EVENT_ACTION_OFF + L.HOST_ACTION_TICKET_OFF, 73n, true);
	const decoded = decodeDriverEvent(bytes);
	assert(decoded.kind === "completion" && decoded.action.kind === HOST_ACTION_NEED_GIFT_ID);
	assertEquals(decoded.action.ticket, 73n);

	event.setUint32(L.DRIVER_EVENT_KIND_OFF, DRIVER_EVENT_SESSION_CLOSED, true);
	event.setUint32(L.DRIVER_EVENT_SECONDARY_COUNT_OFF, 1, true);
	try {
		decodeDriverEvent(bytes);
		throw new Error("accepted a clean close with a secondary failure");
	} catch (error) {
		assert(error instanceof GlowcapError && error.code === INTERNAL);
	}
});
