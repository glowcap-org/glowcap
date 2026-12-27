import { Context, Reachability } from "@glowcap/runtime";
import {
	CLOSED,
	INVALID_ARGUMENT,
	IROH_CONFIG_REACHABILITY_OFF,
	IROH_CONFIG_SIZE,
	IROH_EV_CLOSED,
	IROH_EV_READABLE,
	IROH_READY_EVENT_SIZE,
	WOULD_BLOCK,
} from "@glowcap/runtime/ffi";
import { irohS } from "../ffi.ts";
import { IrohNetlayer } from "../mod.ts";
import { DriverLoop } from "@glowcap/runtime/transport";
import { IO } from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "@glowcap/runtime";
import { _connectIroh, _ensureIrohProvider, dialLocatorForRelay } from "../impl.ts";
import { IrohChannel, IrohLoop } from "../channel.ts";
import { IrohConnection } from "../ffi_archive.ts";
import { alignedBlock } from "../../test/aligned_block.ts";
import { assert, assertEquals } from "../../test/assert.ts";
import { within } from "../../test/channel_pair.ts";

Deno.test("one iroh readiness signal can supply multiple bounded reads", async () => {
	const reads = [WOULD_BLOCK, 1, 2, CLOSED];
	const netlayer = await IrohNetlayer.open({ reachability: Reachability.Direct }, new Uint8Array(32));
	const loop = new IrohLoop(netlayer);
	const connection = (id: bigint, reads: number[]) => ({
		key: () => id,
		release() {},
		tryReadInto(buf: Uint8Array) {
			const value = reads.shift() ?? CLOSED;
			// The archive's fault is thrown, and its other codes are returned.
			if (value === IO) throw new GlowcapError(IO, "conn_try_read: connection lost");
			if (value < 0) return value;
			buf[0] = value;
			return 1;
		},
	} as IrohConnection);
	const conn = connection(7n, reads);
	const lost = connection(8n, [WOULD_BLOCK, IO]);
	const closing = connection(9n, [WOULD_BLOCK, 1]);
	try {
		for (const c of [conn, lost, closing]) loop.register(c);
		const channel = new IrohChannel(conn, loop);
		const local = new IrohChannel(closing, loop);
		const interrupted = local.read();
		const fault = new IrohChannel(lost, loop).read().catch((error: unknown) => error);
		const pending = channel.read();
		netlayer.drainReady = (buf) => {
			const view = new DataView(buf.buffer);
			view.setBigUint64(0, conn.key(), true);
			view.setUint32(8, IROH_EV_READABLE | IROH_EV_CLOSED, true);
			view.setBigUint64(IROH_READY_EVENT_SIZE, lost.key(), true);
			view.setUint32(IROH_READY_EVENT_SIZE + 8, IROH_EV_CLOSED, true);
			view.setBigUint64(2 * IROH_READY_EVENT_SIZE, closing.key(), true);
			view.setUint32(2 * IROH_READY_EVENT_SIZE + 8, IROH_EV_READABLE, true);
			return 3;
		};
		loop.start();
		await local.close();
		assertEquals(await interrupted, null);
		const error = await fault;
		assert(error instanceof GlowcapError && error.code === IO);
		const first = await pending;
		const second = await channel.read();
		assertEquals(first?.length, 1);
		assertEquals(first?.[0], 1);
		assertEquals(second?.[0], 2);
		assertEquals(await channel.read(), null);
	} finally {
		loop.close();
		await netlayer.release();
	}
});

Deno.test("a closed record waits for the sidecar's answer, and a failed iroh loop fails its reads", async () => {
	const netlayer = await IrohNetlayer.open({ reachability: Reachability.Direct }, new Uint8Array(32));
	const loop = new IrohLoop(netlayer);
	const failure = new Error("readiness drain failed");
	const probes: number[] = [];
	// The writer can report the end before the reader has recorded its cause.
	const reads = [WOULD_BLOCK, WOULD_BLOCK, 1, WOULD_BLOCK];
	const conn = Object.assign(Object.create(IrohConnection.prototype), {
		key: () => 7n,
		release() {},
		tryReadInto(buf: Uint8Array) {
			const value = reads.shift() ?? WOULD_BLOCK;
			probes.push(value);
			if (value > 0) buf[0] = value;
			return value;
		},
	});
	let records = 2;
	const drain = netlayer.drainReady.bind(netlayer);
	netlayer.drainReady = (buf, cap) => {
		// The sidecar wakes again only once its own queue is empty.
		drain(buf, cap);
		if (records-- === 0) throw failure;
		const view = new DataView(buf.buffer);
		view.setBigUint64(0, 7n, true);
		view.setUint32(8, IROH_EV_CLOSED, true);
		return 1;
	};
	// A cancelled connect queues one real record, which wakes the readiness fd.
	let request = 100n;
	const wake = () => {
		netlayer.startConnect(++request, netlayer.nodeId(), "127.0.0.1:9");
		netlayer.cancelConnect(request);
	};
	try {
		loop.register(conn);
		const channel = new IrohChannel(conn, loop);
		const first = channel.read();
		loop.start();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(probes.length, 2);
		wake();
		assertEquals((await within(first, 5_000, "the read after the closed record"))?.[0], 1);
		const parked = channel.read().catch((error: unknown) => error);
		wake();
		assert(
			await within(parked, 5_000, "the read parked on a failed loop") === failure,
			"the parked read lost the loop's failure",
		);
		assert(await channel.read().catch((error: unknown) => error) === failure, "a later read lost it");
		assert(await channel.write(new Uint8Array(1)).catch((error: unknown) => error) === failure, "a write lost it");
		assert(await loop.dial("a", "").catch((error: unknown) => error) === failure, "a dial lost it");
	} finally {
		loop.close();
		await netlayer.release();
	}
});

Deno.test("iroh provider refusal retains a failed release without replacing its reason", async () => {
	const primary = Object.freeze({
		then: () => {
			throw new Error("reason was awaited");
		},
	});
	const cleanup = new Error("release failed");
	let releases = 0;
	const netlayer = Object.create(IrohNetlayer.prototype) as IrohNetlayer;
	netlayer.nodeId = () => "endpoint";
	netlayer.installProvider = () => Promise.reject(primary);
	netlayer.release = () => {
		releases++;
		return Promise.reject(cleanup);
	};
	const loop = Object.create(DriverLoop.prototype) as DriverLoop;
	Object.defineProperty(loop, "wrapperHost", { value: () => ({ seed: new Uint8Array(32) }) });
	const originalOpen = IrohNetlayer.open;
	IrohNetlayer.open = () => Promise.resolve(netlayer);
	try {
		// Catch directly: returning the reason from an async assertion would
		// itself assimilate this thenable and obscure the production result.
		let caught = false;
		try {
			await _ensureIrohProvider(loop, { reachability: Reachability.Direct });
		} catch (error) {
			caught = true;
			assert(error === primary, "provider refusal was replaced");
		}
		assert(caught && releases === 1, "provider rollback skipped or repeated release");
		assert(secondaryFailures(primary)[0] === cleanup, "provider rollback lost the release failure");
	} finally {
		IrohNetlayer.open = originalOpen;
	}
});

Deno.test("off-thread iroh construction returns its worker diagnostic", async () => {
	let failure: unknown;
	try {
		await IrohNetlayer.open(
			{ reachability: Reachability.Direct },
			new Uint8Array(1),
		);
	} catch (error) {
		failure = error;
	}
	if (!(failure instanceof Error)) throw new Error("expected iroh construction to fail");
	if (!failure.message.includes("secret_seed must be empty or exactly 32 bytes")) {
		throw new Error(`missing worker diagnostic: ${failure.message}`);
	}
});

Deno.test("allocator-aware iroh construction returns its worker diagnostic", async () => {
	const context = Context.withAllocator({
		alloc: alignedBlock,
		free: () => {},
	});
	try {
		const seed = new Uint8Array(1);
		const config = new Uint8Array(IROH_CONFIG_SIZE);
		new DataView(config.buffer).setUint32(
			IROH_CONFIG_REACHABILITY_OFF,
			Reachability.Direct,
			true,
		);
		const out = new Uint8Array(8);
		const error = new Uint8Array(257);
		const errorLen = new Uint8Array(8);
		const code = await irohS().glowcap_iroh_netlayer_new_in(
			context.pointer,
			seed,
			BigInt(seed.length),
			config,
			out,
			error,
			BigInt(error.length),
			errorLen,
		);
		if (code !== INVALID_ARGUMENT) {
			throw new Error(`expected invalid argument, got ${code}`);
		}
		const reported = Number(new DataView(errorLen.buffer).getBigUint64(0, true));
		const detail = new TextDecoder().decode(error.subarray(0, reported));
		if (!detail.includes("secret_seed must be empty or exactly 32 bytes")) {
			throw new Error(`missing allocator-aware worker diagnostic: ${detail}`);
		}
	} finally {
		context.release();
	}
});

Deno.test("off-thread iroh construction snapshots its identity seed", async () => {
	const seed = Uint8Array.from({ length: 32 }, (_, index) => index + 1);
	const original = seed.slice();
	const opening = IrohNetlayer.open({ reachability: Reachability.Direct }, seed);
	seed.fill(0xa5);

	const mutatedDuringOpen = await opening;
	let nodeId: string;
	try {
		nodeId = mutatedDuringOpen.nodeId();
	} finally {
		await mutatedDuringOpen.release();
	}

	const baseline = await IrohNetlayer.open(
		{ reachability: Reachability.Direct },
		original,
	);
	try {
		if (baseline.nodeId() !== nodeId) {
			throw new Error("caller mutation changed the off-thread endpoint identity");
		}
	} finally {
		await baseline.release();
	}
});

Deno.test("an iroh dial whose readiness loop cannot start releases its endpoint", async () => {
	const readinessFd = IrohNetlayer.prototype.readinessFd;
	const release = IrohNetlayer.prototype.release;
	const refused = new GlowcapError(IO, "iroh readiness_fd failed");
	let releases = 0;
	IrohNetlayer.prototype.readinessFd = () => {
		throw refused;
	};
	IrohNetlayer.prototype.release = function (this: IrohNetlayer) {
		releases++;
		return release.call(this);
	};
	try {
		const node = "a".repeat(64);
		const dials = [
			() => _connectIroh(node, "", { reachability: Reachability.Direct }),
			() => dialLocatorForRelay(`ocapn://${node}.iroh`, Reachability.Direct),
		];
		for (const [index, dial] of dials.entries()) {
			let observed: unknown;
			try {
				await dial();
			} catch (error) {
				observed = error;
			}
			assert(observed === refused, `dial ${index} ended as ${observed}`);
			assertEquals(releases, index + 1);
		}
	} finally {
		IrohNetlayer.prototype.readinessFd = readinessFd;
		IrohNetlayer.prototype.release = release;
	}
});
