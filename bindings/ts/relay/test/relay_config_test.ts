import { relayBytes, type RelayConfig } from "../relay.ts";
import { secondaryFailures } from "@glowcap/runtime";
import { BINDING_RELAY_IDLE_TIMEOUT_MAX_MS } from "@glowcap/abi";
import { assertEquals, assertIncludes } from "../../test/assert.ts";

Deno.test("relayBytes refuses an idle timeout that is not 0 or whole milliseconds in range", async () => {
	let touched = false;
	const source = { read: () => (touched = true, Promise.resolve(null)) };
	const sink = { write: () => (touched = true, Promise.resolve()) };
	const channel = {
		read: () => (touched = true, Promise.resolve(null)),
		write: () => (touched = true, Promise.resolve()),
		close: () => Promise.resolve(),
	};
	const refused = [Number.NaN, -1, 1.5, Number.POSITIVE_INFINITY, BINDING_RELAY_IDLE_TIMEOUT_MAX_MS + 1];
	for (const idleTimeoutMs of refused) {
		let thrown: unknown = null;
		try {
			await relayBytes(source, sink, channel, { idleTimeoutMs, maxBytesPerSession: 0 }, () => Promise.resolve());
		} catch (error) {
			thrown = error;
		}
		if (!(thrown instanceof RangeError)) throw new Error(`idleTimeoutMs ${idleTimeoutMs} was not refused`);
		assertIncludes(thrown.message, "idleTimeoutMs");
		assertIncludes(thrown.message, String(idleTimeoutMs));
	}
	assertEquals(touched, false);
	for (const idleTimeoutMs of [0, 1, BINDING_RELAY_IDLE_TIMEOUT_MAX_MS]) {
		await relayBytes(source, sink, channel, { idleTimeoutMs, maxBytesPerSession: 0 }, () => Promise.resolve());
	}
});

Deno.test("relayBytes refuses a maxBytesPerSession that is not a whole number from 0", async () => {
	const source = { read: () => Promise.resolve(null) };
	const sink = { write: () => Promise.resolve() };
	const channel = {
		read: () => Promise.resolve(null),
		write: () => Promise.resolve(),
		close: () => Promise.resolve(),
	};
	const refused: unknown[] = [Number.NaN, -1, 1.5, Number.POSITIVE_INFINITY, "500", Symbol("cap")];
	for (const maxBytesPerSession of refused) {
		const rejection = await relayBytes(
			source,
			sink,
			channel,
			{ idleTimeoutMs: 0, maxBytesPerSession } as unknown as RelayConfig,
			() => Promise.resolve(),
		).catch((error) => error);
		if (!(rejection instanceof RangeError)) {
			throw new Error(`maxBytesPerSession ${String(maxBytesPerSession)} was not refused with a RangeError`);
		}
		assertIncludes(rejection.message, "maxBytesPerSession");
	}
	const quoted = await relayBytes(
		source,
		sink,
		channel,
		{ idleTimeoutMs: 0, maxBytesPerSession: "500" } as unknown as RelayConfig,
		() => Promise.resolve(),
	).catch((error) => error);
	assertIncludes(quoted.message, '"500"');
	for (const maxBytesPerSession of [0, 1, 1073741824]) {
		await relayBytes(source, sink, channel, { idleTimeoutMs: 0, maxBytesPerSession }, () => Promise.resolve());
	}
});

Deno.test("relayBytes closes both legs when it refuses its config", async () => {
	let channelClosed = 0;
	let sourceClosed = 0;
	let touched = false;
	const rejection = await relayBytes(
		{ read: () => (touched = true, Promise.resolve(null)) },
		{ write: () => (touched = true, Promise.resolve()) },
		{
			read: () => (touched = true, Promise.resolve(null)),
			write: () => (touched = true, Promise.resolve()),
			close: () => (channelClosed++, Promise.resolve()),
		},
		{ idleTimeoutMs: -1, maxBytesPerSession: 0 },
		() => (sourceClosed++, Promise.resolve()),
	).catch((error) => error);
	if (!(rejection instanceof RangeError)) throw new Error(`refusal rejected as ${String(rejection)}`);
	assertEquals(channelClosed, 1);
	assertEquals(sourceClosed, 1);
	assertEquals(touched, false);
});

Deno.test("relayBytes retains a teardown failure after a refused config", async () => {
	const closeFailure = new Error("channel close failed");
	const rejection = await relayBytes(
		{ read: () => Promise.resolve(null) },
		{ write: () => Promise.resolve() },
		{
			read: () => Promise.resolve(null),
			write: () => Promise.resolve(),
			close: () => Promise.reject(closeFailure),
		},
		{ idleTimeoutMs: 1.5, maxBytesPerSession: 0 },
		() => Promise.resolve(),
	).catch((error) => error);
	if (!(rejection instanceof RangeError)) throw new Error(`refusal rejected as ${String(rejection)}`);
	assertEquals(secondaryFailures(rejection)[0], closeFailure);
});

Deno.test("relayBytes reads its limits once, so a mutated config changes nothing", async () => {
	const config: RelayConfig = { idleTimeoutMs: 40, maxBytesPerSession: 0 };
	let finishChannelRead!: (value: Uint8Array | null) => void;
	let deliveredChunk = false;
	let finishSourceRead!: (value: Uint8Array | null) => void;
	let sourceClosed = false;
	const relayed = relayBytes(
		{
			read: () =>
				new Promise<Uint8Array | null>((resolve) => {
					finishSourceRead = resolve;
					if (deliveredChunk) return;
					deliveredChunk = true;
					setTimeout(() => resolve(new Uint8Array(1)), 10);
				}),
		},
		{ write: () => Promise.resolve() },
		{
			read: () => new Promise<Uint8Array | null>((resolve) => finishChannelRead = resolve),
			write: () => Promise.resolve(),
			close: () => {
				finishChannelRead(null);
				return Promise.resolve();
			},
		},
		config,
		() => (sourceClosed = true, finishSourceRead(null), Promise.resolve()),
	);
	config.idleTimeoutMs = 0;
	config.maxBytesPerSession = Number.NaN;
	let raceTimer: ReturnType<typeof setTimeout> | undefined;
	let outcome: string;
	try {
		outcome = await Promise.race([
			relayed.then(() => "settled"),
			new Promise<string>((resolve) => {
				raceTimer = setTimeout(() => resolve("idle timer never fired"), 2000);
			}),
		]);
	} finally {
		clearTimeout(raceTimer);
	}
	assertEquals(outcome, "settled");
	assertEquals(sourceClosed, true);
});

Deno.test("relayBytes closes both legs when reading its config throws", async () => {
	const unreadable = new Error("idleTimeoutMs getter threw");
	const config: RelayConfig = {
		get idleTimeoutMs(): number {
			throw unreadable;
		},
		maxBytesPerSession: 0,
	};
	let channelClosed = 0;
	let sourceClosed = 0;
	const rejection = await relayBytes(
		{ read: () => Promise.resolve(null) },
		{ write: () => Promise.resolve() },
		{
			read: () => Promise.resolve(null),
			write: () => Promise.resolve(),
			close: () => (channelClosed++, Promise.resolve()),
		},
		config,
		() => (sourceClosed++, Promise.resolve()),
	).catch((error) => error);
	assertEquals(rejection, unreadable);
	assertEquals(channelClosed, 1);
	assertEquals(sourceClosed, 1);
});
