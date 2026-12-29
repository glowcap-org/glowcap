// When this binding gives a Host the time, so the Host can measure how long
// input has stayed refused for memory.
import { HOST_MEMORY_RETRY_MS, OK } from "@glowcap/abi";
import { Host } from "../host.ts";
import type { Ptr } from "../internal/ffi/runtime.ts";
import { assert, assertEquals } from "../../test/assert.ts";
import { replacing } from "../../test/host_calls.ts";
import { withVirtualClock } from "../../test/channel_pair.ts";

Deno.test("a Host is given the time after a drain and at each interval while it has a wait to measure", async () => {
	const host = new Host();
	const inbox = host.spawn(() => null);
	// A wait is running, then it runs out, then nothing waits.
	const answers = [100n, 0n, -1n];
	const askedAt: number[] = [];
	const calls = {
		glowcap_host_memory_progress(_host: Ptr, _now: number | bigint, out: Uint8Array) {
			askedAt.push(performance.now());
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
			// With nothing waiting the timer stops.
			for (let tick = 0; tick < 3; tick++) await wait(HOST_MEMORY_RETRY_MS);
			assertEquals(askedAt.length, 3);
			await host.close();
		});
	});
	assertEquals(host.takeFailures().length, 0);
});
