// Session construction keeps the operation failure when retiring its channel fails.
import { CLOSED, DESIGNATOR_SCHEME_ADDRESS, TIMEOUT, WOULD_BLOCK } from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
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
	const parkedMs = 120;
	const budgetMs = 40;
	let reads = 0;
	let endRead: (chunk: Uint8Array | null) => void = () => {};
	const channel: Channel = {
		read() {
			reads++;
			// The partner arrives after the park, sends nothing useful, and stalls.
			if (reads === 1) {
				return new Promise((resolve) => setTimeout(() => resolve(new Uint8Array(0)), parkedMs));
			}
			return new Promise((resolve) => {
				endRead = resolve;
			});
		},
		write: () => Promise.resolve(),
		close: () => endRead(null),
	};
	const started = performance.now();
	try {
		const observed = await assertRejects(() =>
			Session.establishAccepted(host, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: "127.0.0.1:1",
				channel,
				verifiedChannelKey: null,
			}, { afterFirstInboundMs: budgetMs })
		);
		assert(observed instanceof GlowcapError && observed.code === TIMEOUT, `stalled partner: ${observed}`);
		const elapsed = performance.now() - started;
		assert(elapsed >= parkedMs, `the budget ran during the park: ${elapsed}ms`);
	} finally {
		await host.close();
	}
});
