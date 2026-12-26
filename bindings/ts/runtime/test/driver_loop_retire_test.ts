import { INTERNAL, LIFECYCLE_CLOSED, TIMEOUT } from "@glowcap/abi";
import { DriverLoop } from "../driver_loop.ts";
import { Parker } from "../driver_loop/parker.ts";
import type { DriverListener } from "../driver_loop.ts";
import { GlowcapError } from "../errors.ts";
import { Host } from "../host.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { DriverServer } from "../internal/server.ts";
import { Runtime } from "../runtime.ts";
import * as tcp from "../../tcp/mod.ts";
import { assert } from "../../test/assert.ts";
import { within } from "../../test/channel_pair.ts";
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

/** Park one fake loop over a libc whose `poll` answers from `results`, then
 * `-1` for good. The loop asks to leave after `steps` steps. */
async function parkOver(results: number[], steps: number) {
	const seen = { polls: 0, steps: 0, failures: [] as unknown[] };
	const parker = new Parker(() => ({
		dup: () => -1,
		poll: () => Promise.resolve(seen.polls++ < results.length ? results[seen.polls - 1] : -1),
		close: () => 0,
	}));
	await parker.join(
		{ parkWake: () => {}, parkWantsExit: () => seen.steps >= steps, stepFromPark: () => void seen.steps++ },
		-1,
		(error) => seen.failures.push(error),
	);
	return seen;
}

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
	const idle = { parkWake: () => {}, parkWantsExit: () => false, stepFromPark: () => {} };
	const parker: Parker = new Parker(() => ({
		dup: () => -1,
		poll: () => {
			if (++polls === 9) joined = parker.join(idle, -1, (error) => late.push(error));
			return Promise.resolve(-1);
		},
		close: () => 0,
	}));
	await parker.join(idle, -1, () => {});
	assert(joined != null, "the second loop never joined");
	await joined;
	assert(late.length === 1, `the late loop saw ${late.length} failures`);
});

Deno.test("a loop that joins as soon as the last one leaves is parked", async () => {
	const parker = new Parker(() => ({ dup: () => -1, poll: () => Promise.resolve(0), close: () => 0 }));
	const leaving = { parkWake: () => {}, parkWantsExit: () => true, stepFromPark: () => {} };
	await parker.join(leaving, -1, () => {});
	await parker.join(leaving, -1, () => {});
});

Deno.test("serve and close share a spent grace the close meets first", async () => {
	const host = new Host();
	const server = await tcp.listen("127.0.0.1", 0, { host });
	const runtime = await Runtime.open({ providers: [tcp.provider({ profiles: [tcp.plain] })] });
	try {
		const accepting = server[Symbol.asyncIterator]().next();
		const session = await runtime.connect(tcp.locator("127.0.0.1", server.port));
		const incoming = await accepting;
		assert(!incoming.done, "the server accepted no partner");
		const partner = outcome(incoming.value.serve());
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
	} finally {
		await runtime.close();
		await server.close();
		await host.close();
	}
});
