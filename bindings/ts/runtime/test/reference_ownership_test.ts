// Every native retain goes back to its Host. Failed adoption queues it, and a
// refused release is kept or dropped by the rule `glowcap_host_ref_release`
// states.
import { HOST_MEMORY_RETRY_MS, INTERNAL, NOT_FOUND, OK, WOULD_BLOCK } from "@glowcap/abi";
import { real, replacing } from "../../test/host_calls.ts";
import { StagingAllocationError } from "../adapter.ts";
import { encodeArgs } from "../abi_value.ts";
import { ffi } from "../internal/ffi/runtime.ts";
import { Context } from "../context.ts";
import { HostGc } from "../gc.ts";
import { L } from "../internal/layout.ts";
import { secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { Ref, refFromId } from "../value.ts";
import { assert, assertDeepEquals, assertEquals, assertRejects, rejects } from "../../test/assert.ts";
import { within, withVirtualClock } from "../../test/channel_pair.ts";
import { StarvingAllocator, withRig } from "../../test/ending_rig.ts";

Deno.test("reference adoption parks its retain when finalizer registration fails", () => {
	for (const refusesSchedule of [false, true]) {
		const failure = new Error("registration refused");
		const cleanup = new Error("scheduler refused");
		class RefusingGc extends HostGc {
			override trackRef(ref: Ref): Ref {
				super.trackRef(ref);
				if (ref.id === 19n) throw failure;
				return ref;
			}
		}
		const gc = new RefusingGc();
		gc.bind({
			released: false,
			hostRaw: 0n,
			kick() {},
			insideTurn: false,
			recordRelease(error) {
				throw error;
			},
			releaseKept() {},
			abandonVow() {},
			scheduleDrain() {
				if (refusesSchedule) throw cleanup;
			},
		});
		let observed: unknown;
		try {
			gc.adoptRef(19n);
		} catch (error) {
			observed = error;
		}
		assert(observed === failure, "adoption replaced its original failure");
		assertEquals(gc.pending.length, 1);
		assertEquals(gc.pending[0], 19n);
		if (refusesSchedule) {
			assert(secondaryFailures(failure).includes(cleanup), "cleanup failure was lost");
			continue;
		}
		gc.pending.length = 0;
		const args = [refFromId(17n), [refFromId(19n), refFromId(17n)]];
		const keep: Uint8Array[] = [];
		const encoded = encodeArgs(args, keep);
		const error = rejects(() => gc.readTurnArguments(ffi.pointerOf(encoded), 2n), failure.message);
		assert(error === failure, "batch adoption replaced its original failure");
		assertDeepEquals(gc.pending.map(Number), [17, 19, 17]);
	}
});

/** The operations a Host recorded a failure for since the last call. */
function recorded(host: Host): string[] {
	return host.takeFailures().map((failure) => failure.operation);
}

Deno.test("a release refused for good is recorded once and holds back no other", async () => {
	const host = new Host();
	try {
		const spawned = host.spawn(() => null);
		const { id } = spawned;
		// The Host never issued this id, so no later release can succeed.
		host.discardGcArgument(refFromId(0xffff_ffff_ffffn));
		host.discardGcArgument(spawned);
		host.drainGc();
		await host.kickActions();
		// The Host knows no capability whose every retain is back.
		await assertRejects(async () => await host.retain(refFromId(id)), "UnknownCapability");
		assertDeepEquals(recorded(host), ["host.release"]);
		// The scheduled drain and a later verb have nothing left to try.
		await new Promise((resolve) => setTimeout(resolve, 1));
		host.drainGc();
		assertDeepEquals(recorded(host), []);
	} finally {
		await host.close();
	}
});

Deno.test("a release refused for want of memory is made again on an idle Host", async () => {
	const allocator = new StarvingAllocator();
	using context = Context.withAllocator(allocator);
	const host = new Host(undefined, { context });
	await withRig(
		async ({ accepted, acceptSide, dialed }) => {
			dialed.publish("inbox", () => null);
			const far = await accepted.fetch("inbox");
			await new Promise((resolve) => setTimeout(resolve, 1));
			let releases = 0;
			const released = Promise.withResolvers<void>();
			const write = acceptSide.write;
			acceptSide.write = (data) => {
				if (new TextDecoder().decode(data).includes("op:gc-exports")) {
					releases++;
					released.resolve();
				}
				return write(data);
			};
			host.discardGcArgument(far);
			await withVirtualClock(async () => {
				allocator.starving = true;
				host.drainGc();
				// The drain the discard scheduled finds no memory either.
				await new Promise((resolve) => setTimeout(resolve, 1));
				allocator.starving = false;
				await within(released.promise, 2_000, "the release that waited for memory");
			});
			assertEquals(releases, 1);
			assertDeepEquals(recorded(host), []);
		},
		undefined,
		undefined,
		host,
	);
});

Deno.test("a release drained inside a behavior waits for the turn to end", async () => {
	await withRig(async ({ accepted, acceptSide, dialed }) => {
		const { host } = accepted;
		dialed.publish("inbox", () => null);
		const far = await accepted.fetch("inbox");
		assert(far instanceof Ref, "the fetch settled without a capability");
		const answer = accepted.send(far, "ask", []);
		await answer;
		let releases = 0;
		const write = acceptSide.write;
		acceptSide.write = (data) => {
			if (new TextDecoder().decode(data).includes("op:gc-answers")) releases++;
			return write(data);
		};
		const drained = Promise.withResolvers<void>();
		const inbox = host.spawn(() => {
			// The Host refuses a promise's release inside a callback.
			host.parkVowRelease(answer.farVow(host));
			host.drainGc();
			drained.resolve();
			return null;
		});
		host.tell(inbox, "drain", []);
		await within(drained.promise, 2_000, "the drain inside the behavior");
		await new Promise((resolve) => setTimeout(resolve, 5));
		assertDeepEquals(recorded(host), []);
		assertEquals(releases, 1);
	});
});

Deno.test("a reference released inside a behavior does not wait for the turn", async () => {
	const host = new Host();
	try {
		const spawned = host.spawn(() => null);
		const { id } = spawned;
		const retained = Promise.withResolvers<unknown>();
		const inbox = host.spawn(() => {
			host.discardGcArgument(spawned);
			host.drainGc();
			try {
				retained.resolve(host.retain(refFromId(id)));
			} catch (error) {
				retained.resolve(error);
			}
			return null;
		});
		host.tell(inbox, "drain", []);
		const observed = await within(retained.promise, 2_000, "the drain inside the behavior");
		assert(String(observed).includes("UnknownCapability"), `the reference outlived its release: ${observed}`);
		assertDeepEquals(recorded(host), []);
	} finally {
		await host.close();
	}
});

Deno.test("a behavior that a release runs makes no release twice", async () => {
	await withRig(async ({ accepted, dialed }) => {
		const { host } = accepted;
		const names = ["first", "second", "third"];
		for (const name of names) dialed.host.publish(name, () => null);
		const far = await Promise.all(names.map((name) => accepted.fetch(name)));
		await new Promise((resolve) => setTimeout(resolve, 1));
		let releasing = false;
		let nested = 0;
		const inbox = host.spawn(() => {
			if (releasing) nested++;
			host.drainGc();
			return null;
		});
		host.tell(inbox, "drain", []);
		for (const ref of far) host.discardGcArgument(ref);
		releasing = true;
		host.drainGc();
		releasing = false;
		assertEquals(nested, 1);
		assertDeepEquals(recorded(host), []);
	});
});

Deno.test("a deferred answer's refused break follows the release rule", async () => {
	for (const [code, clears] of [[INTERNAL, true], [WOULD_BLOCK, true], [NOT_FOUND, false]] as const) {
		await withRig(async ({ accepted, dialed }) => {
			const { host } = dialed;
			host.publish("failing", () => Promise.reject(new Error("no answer")));
			const failing = await accepted.fetch("failing");
			assert(failing instanceof Ref, "the fetch settled without a capability");
			let tries = 0;
			const calls = {
				glowcap_host_resolver_abandon(...args: unknown[]) {
					tries++;
					return clears && tries === 3 ? real.glowcap_host_resolver_abandon(...args) : code;
				},
			};
			await replacing(calls, async () => {
				const waited = await withVirtualClock(async () => {
					const asked = accepted.send(failing, "ask", []);
					const settled = asked.then(() => "an answer", String);
					if (clears) {
						const outcome = await within(settled, 3_000, "the break that waited to be made");
						assert(outcome.includes("no answer"), `the caller saw ${outcome}`);
					} else {
						await new Promise((resolve) => setTimeout(resolve, 1_000));
					}
				});
				// The Host's own drains try it too, and only its tick is left at the end.
				if (clears) assert(Math.round(waited) >= HOST_MEMORY_RETRY_MS, `the retry took ${waited} ms`);
			});
			assertEquals(tries, clears ? 3 : 1);
			assertDeepEquals(recorded(host), clears ? [] : ["host.release"]);
		});
	}
});

Deno.test("a release pass keeps retries, interrupted work and new arrivals in order", async () => {
	const gc = new HostGc();
	const attempts: bigint[] = [];
	const failure = new Error("interrupted before the native call");
	gc.bind({
		released: false,
		hostRaw: 0n,
		insideTurn: false,
		kick() {},
		recordRelease(error) {
			throw error;
		},
		releaseKept() {},
		abandonVow() {},
		scheduleDrain() {},
	});
	gc.pending.push(7n, 7n, 11n, 17n);
	const calls = {
		glowcap_host_ref_release(_host: unknown, bytes: Uint8Array) {
			attempts.push(new DataView(bytes.buffer, bytes.byteOffset).getBigUint64(L.REF_ID_OFF, true));
			if (attempts.length === 1) {
				gc.pending.push(19n);
				gc.drainGc();
				return WOULD_BLOCK;
			}
			if (attempts.length === 3) throw failure;
			return OK;
		},
	};
	await replacing(calls, () => {
		assert(rejects(() => gc.drainGc(), failure.message) === failure);
		assertDeepEquals(attempts.map(Number), [7, 7, 11]);
		assertDeepEquals(gc.pending.map(Number), [7, 11, 17, 19]);
		gc.drainGc();
		assertDeepEquals(attempts.slice(3).map(Number), [7, 11, 17, 19]);
		assertEquals(gc.pending.length, 0);
	});
});

Deno.test("a staging refusal preserves both explicit and parked release rights", async () => {
	await using host = new Host();
	const ref = host.spawn(() => null);
	const failure = new StagingAllocationError("no staging memory");
	let attempts = 0;
	await replacing({
		glowcap_host_ref_release() {
			attempts++;
			if (attempts === 1) assert(ref.released, "the handle must be reserved across callbacks");
			throw failure;
		},
	}, () => {
		assert(rejects(() => host.release(ref), failure.message) === failure);
		assert(!ref.released);
		host.discardGcArgument(ref);
		host.drainGc();
	});
	assert(attempts >= 2);
	host.drainGc();
	assertEquals(host.takeFailures().length, 0);
});
