import {
	DRIVER_EVENT_COMPLETION,
	DRIVER_EVENT_SESSION_CLOSED,
	INTERNAL,
	IO,
	LIFECYCLE_CLOSED,
	OK,
	TIMEOUT,
} from "@glowcap/abi";
import { DriverLoop } from "../driver_loop.ts";
import { Parker } from "../driver_loop/parker.ts";
import type { DriverListener } from "../driver_loop.ts";
import { GlowcapError } from "../errors.ts";
import { Host } from "../host.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { L } from "../internal/layout.ts";
import { DriverServer } from "../internal/server.ts";
import { Runtime } from "../runtime.ts";
import { Ref } from "../value.ts";
import type { Session } from "../session.ts";
import * as tcp from "../../tcp/mod.ts";
import { assert } from "../../test/assert.ts";
import { within, withVirtualClock } from "../../test/channel_pair.ts";
import { real, replacing } from "../../test/host_calls.ts";
import { outcome } from "../../test/ending_rig.ts";

Deno.test("a server retiring a failed loop latches the refusal it does not wait for", async () => {
	// A server requests its owned loop's retirement without waiting for it, so
	// the loop's refusal has no caller. It must land in the Host's callerless
	// journal, not become an unhandled rejection that kills the process.
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const failure = new GlowcapError(INTERNAL, "driver loop failed");
	loop.stepNow = () => {
		throw failure;
	};
	loop.scheduleStep();
	await new Promise((resolve) => setTimeout(resolve, 0));
	// A stub listener: admission is already stopped, and only the owned loop's
	// retirement is under test.
	const listener = { host, close: () => Promise.resolve() } as unknown as DriverListener;
	const server = new DriverServer({ listener, ownedLoop: loop });
	await server.close();
	await new Promise((resolve) => setTimeout(resolve, 0));
	const retained = host.takeFailures();
	assert(
		retained.length === 1 && retained[0].operation === "driver-server.loop.retire",
		`the refusal was not latched: ${JSON.stringify(retained.map((f) => f.operation))}`,
	);
	assert(retained[0].primaryMessage === failure.message, "the latched failure is not the loop's");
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

Deno.test("serve and every close share the failure a loop session ended with", async () => {
	for (const ending of ["partner", "close"] as const) {
		await withLoopSession(async (session, partner) => {
			const partnerServing = outcome(partner.serve());
			const serving = outcome(session.serve());
			const calls = changingEvents((event, kind) => {
				if (kind === DRIVER_EVENT_SESSION_CLOSED) event.setInt32(L.DRIVER_EVENT_PRIMARY_RESULT_OFF, IO, true);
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
