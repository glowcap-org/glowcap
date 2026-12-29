// When this binding gives a Host the time, so the Host can measure how long
// input has stayed refused for memory.
import { DESIGNATOR_SCHEME_KEY, HOST_MEMORY_RETRY_MS, OK } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { Host, machineMemoryShare } from "../host.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { bareLocator } from "../locator.ts";
import { Session } from "../session.ts";
import { assert, assertEquals } from "../../test/assert.ts";
import { replacing } from "../../test/host_calls.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";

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

Deno.test("a Host is given the time after a drain and at each interval while it has a wait to measure", async () => {
	const host = new Host();
	const inbox = host.spawn(() => null);
	// A wait is running, then it runs out, then nothing waits.
	const answers = [100n, 0n, -1n];
	const askedAt: number[] = [];
	const givenMs: number[] = [];
	const calls = {
		glowcap_host_memory_progress(_host: Ptr, now: number | bigint, out: Uint8Array) {
			askedAt.push(performance.now());
			givenMs.push(Number(now));
			new DataView(out.buffer, out.byteOffset).setBigInt64(0, answers.shift() ?? -1n, true);
			return OK;
		},
	};
	const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
	await withVirtualClock(async () => {
		await replacing(calls, async () => {
			host.tell(inbox, "hear", []);
			await wait(1);
			assertEquals(askedAt.length, 1);
			// The interval gives it again with no drain. The wait has run
			// out, so a drain follows, and that drain asks once more.
			await wait(HOST_MEMORY_RETRY_MS);
			assertEquals(askedAt.length, 3);
			assert(
				askedAt[1] - askedAt[0] > HOST_MEMORY_RETRY_MS - 2,
				`asked again after ${askedAt[1] - askedAt[0]} ms`,
			);
			assert(
				givenMs[1] - givenMs[0] > HOST_MEMORY_RETRY_MS - 2,
				`the Host was given a time ${givenMs[1] - givenMs[0]} ms later`,
			);
			// With nothing waiting the timer stops.
			for (let tick = 0; tick < 3; tick++) await wait(HOST_MEMORY_RETRY_MS);
			assertEquals(askedAt.length, 3);
			await host.close();
		});
	});
	assertEquals(host.takeFailures().length, 0);
});
