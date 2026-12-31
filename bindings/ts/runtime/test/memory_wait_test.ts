// When this binding gives a Host the time, so the Host can measure how long
// input has stayed refused for memory.
import {
	DESIGNATOR_SCHEME_KEY,
	HOST_ACTION_CLOSE,
	HOST_ACTION_FLUSH,
	HOST_ACTION_RESUME,
	HOST_MEMORY_RETRY_MS,
	INTERNAL,
	OK,
} from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { Host, machineMemoryShare } from "../host.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { L } from "../internal/layout.ts";
import { bareLocator } from "../locator.ts";
import { Session } from "../session.ts";
import { SessionEnd } from "../session/end.ts";
import { assert, assertDeepEquals, assertEquals } from "../../test/assert.ts";
import { BusyHost, outcome, withSealedPair } from "../../test/ending_rig.ts";
import { replacing } from "../../test/host_calls.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import { pressureChoices } from "../../test/pressure.ts";

/** Give the server the least memory limit it accepts, and return it. */
function leastLimit(server: Host): number {
	let low = server.memoryAllocated();
	let high = low + 2 ** 30;
	while (low < high) {
		const middle = Math.floor((low + high) / 2);
		try {
			server.setMemoryLimit(middle);
			high = middle;
		} catch (error) {
			if (!(error instanceof GlowcapError)) throw error;
			low = middle + 1;
		}
	}
	server.setMemoryLimit(low);
	return low;
}

/** Two Hosts with one session between them, the server publishing `echo`. */
async function withPair(
	body: (server: Host, accepted: Session, dialed: Session) => Promise<void>,
): Promise<void> {
	const server = new Host();
	const client = new Host();
	try {
		server.publish("echo", (_verb, args) => args[0]);
		const [dialSide, acceptSide] = channelPair(4096);
		const designator = server.sealedDesignator();
		server.setAdvertisedLocator(bareLocator("noise-tcp", designator));
		client.setAdvertisedLocator(bareLocator("noise-tcp", client.sealedDesignator()));
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(server, {
				transport: "noise-tcp",
				designatorScheme: DESIGNATOR_SCHEME_KEY,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(client, bareLocator("noise-tcp", designator), dialSide, 5_000, null),
		]);
		await body(server, accepted, dialed);
	} finally {
		await client.close().catch(() => {});
		await server.close().catch(() => {});
	}
}

const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

Deno.test("a session whose call stays refused for memory is ended when memory patience runs out", async () => {
	await withPair(async (server, accepted, dialed) => {
		const dialedServing = dialed.serve().catch(() => {});
		leastLimit(server);
		server.setMemoryPatience(20);
		const asking = dialed.fetch("echo").catch(() => {});
		// The default of five seconds would outlast this bound.
		const [ended] = await within(Promise.allSettled([accepted.serve()]), 2_000, "session ended for memory");
		assert(
			ended.status === "rejected" && ended.reason instanceof GlowcapError &&
				ended.reason.message.includes("OutOfMemory"),
			"the session did not end with the memory cause",
		);
		const standing = server.memoryStanding();
		const whole = machineMemoryShare(100);
		assert(whole > 0 && whole - machineMemoryShare(50) * 2 <= 1, `${whole}`);
		assert(standing.refusing && standing.sessionsEnded === 1n, JSON.stringify(standing, (_k, v) => `${v}`));
		await asking;
		await dialedServing;
	});
});

Deno.test("a floor set while a call waits lets the Host read it", async () => {
	await withPair(async (server, accepted, dialed) => {
		const serving = [accepted.serve().catch(() => {}), dialed.serve().catch(() => {})];
		// The least limit is all room for work that frees memory. A limit
		// larger by what the server holds refuses new work from exactly
		// that much, and has room under it for one call.
		const held = server.memoryAllocated();
		server.setMemoryLimit(leastLimit(server) + held - 1);
		let served = false;
		const asking = dialed.fetch("echo").then(() => served = true);
		await pause(HOST_MEMORY_RETRY_MS + 100);
		assert(!served, "a Host that refuses new work served a call");
		server.setMemorySessionFloor(0xffff_ffff);
		await within(asking, 2_000, "call served under the floor");
		await accepted.close().catch(() => {});
		await Promise.all(serving);
	});
});

/** Run one trace of the core's answers and record each clock reading. */
function memoryClock(...answers: bigint[]) {
	const givenMs: number[] = [];
	const calls = {
		glowcap_host_memory_progress(_host: Ptr, now: number | bigint, out: Uint8Array) {
			givenMs.push(Number(now));
			new DataView(out.buffer, out.byteOffset).setBigInt64(0, answers.shift() ?? -1n, true);
			return OK;
		},
	};
	return { givenMs, calls };
}

Deno.test("shortening a memory wait advances the Host deadline without advancing retries", async () => {
	const host = new Host();
	const inbox = host.spawn(() => null);
	const { givenMs, calls } = memoryClock(5_000n, 100n, 0n, -1n);
	await withVirtualClock(async () => {
		await replacing(calls, async () => {
			host.tell(inbox, "hear", []);
			await pause(1);
			assertEquals(givenMs.length, 1);
			host.setMemoryPatience(100);
			await pause(1);
			assertEquals(givenMs.length, 2);
			// The deadline wakes the Host and the resulting drain measures
			// again. The independent I/O retry remains on its original tick.
			const start = performance.now();
			const retried = host.retryTick().then(() => performance.now() - start);
			assertEquals(Math.round(await retried), HOST_MEMORY_RETRY_MS);
			assertEquals(givenMs.length, 4);
			assertEquals(givenMs[2] - givenMs[1], 100);
			await pause(5_000);
			assertEquals(givenMs.length, 4);
			await host.close();
		});
	});
	assertEquals(host.takeFailures().length, 0);
});

Deno.test("the first of a failed write and retirement settles the wait", async () => {
	for (const releaseFirst of [false, true]) {
		const end = new SessionEnd();
		const write = Promise.withResolvers<void>();
		const waiting = outcome(end.until(write.promise));
		const failure = new Error("write failed");
		if (releaseFirst) end.finish();
		write.reject(failure);
		end.finish();
		const result = await waiting;
		if (releaseFirst) assertEquals(result.status, "fulfilled");
		else assert(result.status === "rejected" && result.reason === failure, "retirement hid the write failure");
	}
});

Deno.test("an idle reading cancels a pending memory alarm", async () => {
	const host = new Host();
	const { givenMs, calls } = memoryClock(100n, -1n);
	await withVirtualClock(async () => {
		await replacing(calls, async () => {
			host.measureMemoryWait();
			host.measureMemoryWait();
			await pause(101);
			assertEquals(givenMs.length, 2);
			await host.close();
		});
	});
});

Deno.test("an expired memory deadline leaves a failed drain to its retry", async () => {
	const host = new BusyHost();
	host.failingPops = 1;
	const { givenMs, calls } = memoryClock(0n, 0n, -1n);
	await withVirtualClock(async () => {
		await replacing(calls, async () => {
			await host.tryActions();
			const retry = host.drainRetry;
			assert(retry !== null, "a failed drain must retry");
			// A second kick while paused sees the same expired deadline.
			// Neither reading should schedule a kick of its own.
			await host.tryActions();
			assertEquals(givenMs.length, 2);
			await retry;
			assertEquals(givenMs.length, 3);
			assert(givenMs[2] - givenMs[0] >= HOST_MEMORY_RETRY_MS - 1);
		});
	});
	await host.close();
	assertEquals(host.failuresOf("host.drain"), 1);
});

Deno.test("the writer clock starts between batches even when the next drain is busy or fails", async () => {
	const { givenMs, calls } = memoryClock();
	const ptr = 41n;
	class BatchHost extends BusyHost {
		readonly batch = [HOST_ACTION_FLUSH, HOST_ACTION_FLUSH, HOST_ACTION_RESUME];
		readonly readingsAtFlush: number[] = [];
		readonly writer = {
			raw: ptr,
			requestFlush: () => this.readingsAtFlush.push(givenMs.length),
		} as unknown as Session;

		override nextAction(out: Uint8Array): number {
			const kind = this.batch.shift();
			if (kind == null) return super.nextAction(out);
			const record = new DataView(out.buffer, out.byteOffset);
			record.setUint32(L.HOST_ACTION_KIND_OFF, kind, true);
			L.setPtr(record, L.HOST_ACTION_SESSION_OFF, ptr);
			return OK;
		}

		override getSession(address: Ptr): Session | undefined {
			return address === ptr ? this.writer : super.getSession(address);
		}
	}
	for (const next of ["busy", "overlap", "failed"]) {
		const host = new BatchHost();
		if (next === "busy") host.batch.push(HOST_ACTION_FLUSH, HOST_ACTION_RESUME);
		if (next === "failed") host.failingPops = 1;
		givenMs.length = 0;
		try {
			await replacing(calls, async () => {
				if (next === "busy") await host.tryActions();
				else await Promise.all([host.tryActions(), host.tryActions()]);
			});
			assertDeepEquals(host.readingsAtFlush, next === "busy" ? [0, 0, 1] : [0, 0]);
			assert(givenMs.length > 0, "the batch never gave the Host its clock");
			await host.drainRetry;
			assertEquals(host.failuresOf("host.drain"), next === "failed" ? 1 : 0);
		} finally {
			await host.close();
		}
	}
});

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

Deno.test("pressure histories retry a refused sealed take on FLUSH or the shared tick", async () => {
	await withVirtualClock(async () => {
		await withSealedPair(false, async ({ dialed, accepted, refused, starve }) => {
			accepted.host.publish("name", () => null);
			const served = [outcome(dialed.serve()), outcome(accepted.serve())];
			await within(dialed.fetch("name"), 2_000, "a call before the take is starved");
			const draw = pressureChoices(7);
			for (const flushes of [1, 0, ...Array.from({ length: 8 }, () => draw(5))]) {
				const previous = refused.length;
				const blocked = starve();
				const start = performance.now();
				const asking = dialed.fetch("name");
				await within(blocked, 2_000, "the refused take");
				const tick = dialed.host.retryTick();
				for (let i = 0; i < flushes; i++) {
					dialed.requestFlush();
					if (draw(2)) await Promise.resolve();
				}
				await within(asking, 2_000, "the call the kept frame carried");
				if (flushes) {
					assert(performance.now() - start < HOST_MEMORY_RETRY_MS, "FLUSH waited for the retry tick");
					assert(dialed.host.retryTick() === tick, "FLUSH replaced the shared retry tick");
				} else {
					assert(performance.now() - start >= HOST_MEMORY_RETRY_MS - 1, "take retried before its tick");
				}
				assertDeepEquals(refused.slice(previous), [INTERNAL]);
				assertEquals(dialed.host.takeFailures().length, 0);
				await tick;
			}
			await dialed.close();
			await within(Promise.all(served), 2_000, "serve");
		});
	});
});

Deno.test("parked FLUSH and CLOSE stay with their original session when an address is reused", async () => {
	const ptr = 41n;
	const host = new class extends Host {
		readonly batch: number[] = [];

		override nextAction(out: Uint8Array): number {
			const kind = this.batch.shift();
			if (kind === undefined) return super.nextAction(out);
			const record = new DataView(out.buffer);
			record.setUint32(L.HOST_ACTION_KIND_OFF, kind, true);
			L.setPtr(record, L.HOST_ACTION_SESSION_OFF, ptr);
			return OK;
		}
	}();
	const effects: string[] = [];
	const replacement = {
		raw: ptr,
		requestFlush() {
			effects.push("new flush");
			return 1;
		},
		closeAfterFlush: () => effects.push("new close"),
	} as unknown as Session;
	let retired = false;
	const original = {
		get raw() {
			return retired ? 0n : ptr;
		},
		requestFlush() {
			effects.push("old flush");
			queueMicrotask(() => {
				retired = true;
				host.unregisterSession(ptr, original);
				host.registerSession(ptr, replacement);
			});
			return 1;
		},
		closeAfterFlush: () => effects.push("old close"),
	} as unknown as Session;
	try {
		host.registerSession(ptr, original);
		host.batch.push(HOST_ACTION_FLUSH, HOST_ACTION_FLUSH, HOST_ACTION_CLOSE);
		await host.tryActions();
		assertDeepEquals(effects, ["old flush"]);

		host.batch.push(HOST_ACTION_FLUSH, HOST_ACTION_CLOSE);
		await host.tryActions();
		assertDeepEquals(effects, ["old flush", "new flush", "new close"]);
	} finally {
		host.unregisterSession(ptr, original);
		host.unregisterSession(ptr, replacement);
		await host.close();
	}
});

Deno.test("pressure histories give the last alarm and the parked drain one wake each", async () => {
	await withVirtualClock(async () => {
		for (let seed = 0; seed < 12; seed++) {
			const draw = pressureChoices(seed);
			const host = new BusyHost();
			try {
				const answers = Array.from({ length: 2 + draw(10) }, () => BigInt(1 + draw(8)));
				const idle = draw(2) === 0;
				if (idle) answers.push(-1n);
				const { givenMs, calls } = memoryClock(...answers);
				await replacing(calls, async () => {
					for (const _ of answers) host.measureMemoryWait();
					await pause(12);
					assertEquals(givenMs.length, answers.length + Number(!idle));
					if (!idle) {
						const last = answers.length - 1;
						assertEquals(givenMs[last + 1] - givenMs[last], Number(answers[last]));
					}
				});
				host.failingPops = 2;
				await Promise.all(Array.from({ length: 2 + draw(8) }, () => host.tryActions()));
				const retry = host.drainRetry;
				assert(retry !== null);
				for (let i = draw(5); i > 0; i--) await host.tryActions();
				assertEquals(host.failedAt.length, 1);
				await retry;
				assertEquals(host.failedAt.length, 2);
				assert(host.failedAt[1] - host.failedAt[0] >= HOST_MEMORY_RETRY_MS - 1);
			} finally {
				await host.close();
			}
			assertEquals(host.failuresOf("host.drain"), 1);
		}
	});
});
