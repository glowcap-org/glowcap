// Dial report ownership under memory pressure, cancellation and session refusal.
import { HOST_MEMORY_RETRY_MS, INTERNAL, INVALID_ARGUMENT } from "@glowcap/abi";
import { Host } from "../host.ts";
import type { Symbols } from "../internal/ffi/runtime.ts";
import { bareLocator } from "../locator.ts";
import { Session } from "../session.ts";
import { Connector } from "../transport.ts";
import { assert, assertEquals } from "../../test/assert.ts";
import { real, replacing } from "../../test/host_calls.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";
import { outcome } from "../../test/ending_rig.ts";

/** A Host whose every dial fails before it opens a channel. */
function unreachableHost(): Host {
	const host = new Host();
	host.installConnectors([new Connector(["tcp"], () => Promise.reject(new Error("unreachable")))]);
	return host;
}

Deno.test("a dial report refused for want of memory is made again at the interval", async () => {
	const host = new Host();
	let listeners = 0;
	host.installConnectors([
		new Connector(["tcp"], (_host, _locator, { signal }) => {
			assert(signal);
			const add = signal.addEventListener.bind(signal);
			const remove = signal.removeEventListener.bind(signal);
			signal.addEventListener = (...args: Parameters<typeof add>) => {
				if (args[0] === "abort") listeners++;
				add(...args);
			};
			signal.removeEventListener = (...args: Parameters<typeof remove>) => {
				if (args[0] === "abort") listeners--;
				remove(...args);
			};
			return Promise.reject(new Error("unreachable"));
		}),
	]);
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
		assert(listeners === 0, "dial report retained a cancellation listener");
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
