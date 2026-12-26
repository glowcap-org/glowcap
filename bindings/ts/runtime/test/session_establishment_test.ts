// Session construction keeps the operation failure when retiring its channel fails.
import {
	CLOSED,
	DESIGNATOR_SCHEME_ADDRESS,
	DRIVER_MAX_WAIT_MS,
	INVALID_ARGUMENT,
	TIMEOUT,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
import { handshakeBudgetMs } from "../pump.ts";
import { type Channel, Session } from "../session.ts";
import { assert, assertEquals, assertRejects } from "../../test/assert.ts";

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
	let reading!: () => void;
	const started = new Promise<void>((resolve) => reading = resolve);
	let release!: () => void;
	const released = new Promise<null>((resolve) => release = () => resolve(null));
	const channel: Channel = {
		read() {
			reading();
			return released;
		},
		write: () => Promise.resolve(),
		close: release,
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
