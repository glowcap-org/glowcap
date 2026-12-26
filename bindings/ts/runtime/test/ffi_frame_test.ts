import { HOST_MEMORY_RETRY_MS, INTERNAL, INVALID_ARGUMENT, OK } from "@glowcap/abi";
import { FRAME_BYTES_OFF, FRAME_LEN_OFF } from "../internal/constants.ts";
import { ffi, NULL } from "../internal/ffi/runtime.ts";
import { HostGc } from "../gc.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
import { Connector, type ConnectorRequest } from "../transport.ts";
import {
	AsyncFfiFrame,
	AsyncFfiWriteQueue,
	checkedMaxFrameBytes,
	FrameDescriptorScratch,
} from "../transport/ffi_frame.ts";
import { assertDeepEquals, assertEquals, assertRejects } from "../../test/assert.ts";
import { within } from "../../test/channel_pair.ts";
import { replacing } from "../../test/host_calls.ts";

Deno.test("AsyncFfiFrame snapshots caller bytes before a queued FFI write", () => {
	const caller = new Uint8Array([1, 2, 3, 4]);
	const owned = new AsyncFfiFrame(caller, new FrameDescriptorScratch());
	caller.fill(9);

	const argument = owned.argument();
	const view = new DataView(argument.buffer);
	const pointer = view.getBigUint64(FRAME_BYTES_OFF, true);
	const length = Number(view.getBigUint64(FRAME_LEN_OFF, true));
	const bytes = [...new Uint8Array(ffi.readMemory(pointer, length))];
	if (JSON.stringify(bytes) !== JSON.stringify([1, 2, 3, 4])) {
		throw new Error(`expected owned frame bytes, got ${JSON.stringify(bytes)}`);
	}
});

Deno.test("AsyncFfiWriteQueue snapshots before queued execution", async () => {
	const caller = new Uint8Array([1, 2, 3, 4]);
	const queue = new AsyncFfiWriteQueue("test", 4);
	const writing = queue.run(caller, (owned) => {
		const argument = owned.argument();
		const view = new DataView(argument.buffer);
		const pointer = view.getBigUint64(FRAME_BYTES_OFF, true);
		const length = Number(view.getBigUint64(FRAME_LEN_OFF, true));
		const bytes = [...new Uint8Array(ffi.readMemory(pointer, length))];
		if (JSON.stringify(bytes) !== JSON.stringify([1, 2, 3, 4])) {
			throw new Error(`expected queued frame snapshot, got ${JSON.stringify(bytes)}`);
		}
		return Promise.resolve();
	});
	caller.fill(9);
	await writing;
});

Deno.test("AsyncFfiWriteQueue bounds retained payload bytes", async () => {
	const held = Promise.withResolvers<void>();
	const queue = new AsyncFfiWriteQueue("test", 4);
	const first = queue.run(new Uint8Array(3), async () => await held.promise);
	await assertRejects(
		() => queue.run(new Uint8Array(2), () => Promise.resolve()),
		"glowcap test outbound queue exceeded",
	);
	const filling = queue.run(new Uint8Array(1), () => Promise.resolve());
	held.resolve();
	await Promise.all([first, filling]);
	await queue.run(new Uint8Array(4), () => Promise.resolve());
});

Deno.test("AsyncFfiWriteQueue refuses one frame larger than its byte budget", async () => {
	const queue = new AsyncFfiWriteQueue("test", 4);
	await assertRejects(
		() => queue.run(new Uint8Array(5), () => Promise.resolve()),
		"glowcap test outbound queue exceeded",
	);
});

Deno.test("AsyncFfiWriteQueue bounds zero-length write closures", async () => {
	const held = Promise.withResolvers<void>();
	const queue = new AsyncFfiWriteQueue("test", 4);
	const admitted = Array.from(
		{ length: 16 },
		() => queue.run(new Uint8Array(0), async () => await held.promise),
	);
	await assertRejects(
		() => queue.run(new Uint8Array(0), () => Promise.resolve()),
		"glowcap test outbound queue exceeded",
	);
	held.resolve();
	await Promise.all(admitted);
});

Deno.test("AsyncFfiWriteQueue releases admission before starting the next write", async () => {
	const held = Promise.withResolvers<void>();
	const queue = new AsyncFfiWriteQueue("test", 5);
	let nested!: Promise<void>;
	const first = queue.run(new Uint8Array(4), async () => await held.promise);
	const second = queue.run(new Uint8Array(1), () => {
		nested = queue.run(new Uint8Array(1), () => Promise.resolve());
		return Promise.resolve();
	});
	held.resolve();
	await Promise.all([first, second]);
	await nested;
});

Deno.test("checkedMaxFrameBytes refuses values a usize waterline cannot represent", () => {
	for (const invalid of [0, -1, 1.5, Number.NaN, Number.MAX_SAFE_INTEGER + 1]) {
		try {
			checkedMaxFrameBytes(invalid);
		} catch (error) {
			if (error instanceof TypeError) continue;
			throw error;
		}
		throw new Error(`expected ${invalid} to be refused`);
	}
});

Deno.test("HostGc retirement discards queues and ignores late finalizers", () => {
	const gc = new HostGc();
	gc.bind({
		released: false,
		hostRaw: NULL,
		insideTurn: false,
		kick: () => {},
		recordRelease: () => {},
		releaseKept: () => {},
		abandonVow: () => {
			throw new Error("retired GC touched vow state");
		},
		scheduleDrain: () => {
			throw new Error("retired GC scheduled FFI work");
		},
	});
	gc.pending.push(17n);
	gc.pendingVows.push(19n);
	gc.retire();
	gc.parkVow(23n);
	if (gc.pending.length !== 0 || gc.pendingVows.length !== 0) {
		throw new Error("retired GC retained finalizer work");
	}
});

Deno.test("HostGc retries scheduler refusal without duplicating a vow release", () => {
	const gc = new HostGc();
	let refuse = true;
	let scheduled = 0;
	gc.bind({
		released: false,
		hostRaw: NULL,
		insideTurn: false,
		kick: () => {},
		recordRelease: () => {},
		releaseKept: () => {},
		abandonVow: () => {},
		scheduleDrain: () => {
			if (refuse) {
				refuse = false;
				throw new Error("scheduler refused");
			}
			scheduled += 1;
		},
	});
	try {
		gc.parkVow(29n);
	} catch (failure) {
		if (String(failure).includes("scheduler refused")) {
			gc.parkVow(29n);
		} else {
			throw failure;
		}
	}
	if (gc.pendingVows.length !== 1 || gc.pendingVows[0] !== 29n) {
		throw new Error(`scheduler retry duplicated vow release: ${gc.pendingVows}`);
	}
	if (scheduled !== 1) throw new Error("retained vow release was not rescheduled");
});

Deno.test("failed work of one action is on the Host's list, and fails no other call", async () => {
	const host = new Host();
	host.startDialTask(1n, 0n, () => Promise.reject(new Error("the dial task failed")));
	host.trackSessionWriter(Promise.reject(new Error("the writer task failed")));
	await replacing({ glowcap_host_dial_cancelled: () => INVALID_ARGUMENT }, async () => {
		host.startDialCancellation(1n, 0n);
		await new Promise((resolve) => setTimeout(resolve, 1));
	});
	host.spawn(() => null);
	await host.close();
	const failures = host.takeFailures();
	assertDeepEquals(failures.map((failure) => failure.operation), ["host.action", "host.action", "host.action"]);
	const messages = failures.map((failure) => failure.primaryMessage);
	for (const message of ["the dial task failed", "the writer task failed"]) {
		assertEquals(messages.filter((kept) => kept === message).length, 1);
	}
});

Deno.test("a cancelled dial is acknowledged while the Host has no memory to drain", async () => {
	const host = new Host();
	const dialing = Promise.withResolvers<NonNullable<ConnectorRequest["pendingDial"]>>();
	host.installConnectors([
		new Connector(["tcp"], (_host, _locator, { pendingDial, signal }) => {
			if (pendingDial != null) dialing.resolve(pendingDial);
			return new Promise((_resolve, reject) => {
				signal?.addEventListener("abort", () => reject(new Error("the dial stopped")), { once: true });
			});
		}),
	]);
	const fetched = Promise.allSettled([host.fetchAt(bareLocator("tcp", "127.0.0.1:9"), "name")]);
	const { ticket, routeIndex } = await within(dialing.promise, 2_000, "the dial");
	const acknowledged = Promise.withResolvers<void>();
	const calls = {
		glowcap_host_next_action: () => INTERNAL,
		glowcap_host_dial_cancelled: () => (acknowledged.resolve(), OK),
	};
	await replacing(calls, async () => {
		host.startDialCancellation(ticket, routeIndex);
		await within(acknowledged.promise, HOST_MEMORY_RETRY_MS / 2, "the acknowledgement");
	});
	await within(host.close(), 2_000, "the Host's close");
	await fetched;
});

Deno.test("Host enliven refuses after FFI handle retirement", async () => {
	const host = new Host();
	await host.close();
	await assertRejects(() => host.enliven("ocapn://example.invalid.tcp/s"), "host released");
});
