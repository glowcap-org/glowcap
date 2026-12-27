import { INTERNAL, INVALID_ARGUMENT, IO, LIFECYCLE_CLOSED, OK, TIMEOUT } from "@glowcap/abi";
import { DriverLoop } from "../driver_loop.ts";
import { parker } from "../driver_loop/parker.ts";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { loopS } from "../internal/ffi/driver.ts";
import { ffi, type Ptr } from "../internal/ffi/runtime.ts";
import { L } from "../internal/layout.ts";
import type { Session } from "../session.ts";
import { assert, assertEquals, assertRejects } from "../../test/assert.ts";
import { real, replacing } from "../../test/host_calls.ts";

Deno.test("close runs each retained release once in order and records a throwing one", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const ran: string[] = [];
	const refusal = new Error("release refused");
	loop.retainUntilTeardown(() => {
		ran.push("first");
	});
	loop.retainUntilTeardown(() => {
		ran.push("second");
		throw refusal;
	});
	await loop.close();
	assert(ran.join() === "first,second", `releases ran as ${ran.join()}`);
	const retained = host.takeFailures().filter((f) => f.operation === "driver-loop.teardown.release");
	assert(retained.length === 1, `recorded ${retained.length} teardown failures`);
	assert(retained[0].primaryMessage === refusal.message, "the recorded failure is not the throw");
	await loop.close();
	assert(ran.length === 2, "a second close ran the releases again");
});

Deno.test("a background failure runs each retained release once", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	let ran = 0;
	loop.retainUntilTeardown(() => {
		ran++;
	});
	const failure = new GlowcapError(INTERNAL, "driver loop failed");
	loop.stepNow = () => {
		throw failure;
	};
	loop.scheduleStep();
	await new Promise((resolve) => setTimeout(resolve, 0));
	await loop.close().catch(() => {});
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(ran === 1, `the release ran ${ran} times`);
});

for (const parked of [false, true]) {
	Deno.test(`a step that fails during a close fails the close (parked: ${parked})`, async () => {
		const host = new Host();
		const loop = DriverLoop.takeHost(host);
		const retirement = Promise.withResolvers<void>();
		const cleanup = new Error("channel retirement failed");
		host.registerSession(host.raw, {
			retainPartnerAbort: () => {},
			ffiOwnerDidRelease: () => retirement.promise,
		} as Session);
		if (parked) loop.start();
		let ran = 0;
		loop.retainUntilTeardown(() => {
			ran++;
		});
		const failure = new GlowcapError(INTERNAL, "driver loop failed");
		const step = loop.stepNow.bind(loop);
		let steps = 0;
		// The close takes the first step. The scheduled one runs while the
		// close yields, fails, and releases the driver.
		loop.stepNow = () => {
			if (steps++ === 1) throw failure;
			step();
		};
		loop.scheduleStep();
		const closing = loop.close().catch((error: unknown) => error);
		await new Promise((resolve) => setTimeout(resolve, 0));
		const repeated = loop.close().catch((error: unknown) => error);
		const retirementObserved = closing.then(() => secondaryFailures(failure).includes(cleanup));
		await new Promise((resolve) => setTimeout(resolve, 0));
		retirement.reject(cleanup);
		const closed = await closing;
		assert(await retirementObserved, "the failed close returned before channel retirement");
		assert(await repeated === failure, "repeated close lost the primary failure");
		assert(steps === 2, `the loop stepped ${steps} times`);
		assert(closed === failure, `the close settled with ${closed}`);
		assert(ran === 1, `the release ran ${ran} times`);
	});
}

Deno.test("a wake has left the loop before a failure releases it", async () => {
	const loop = DriverLoop.takeHost(new Host());
	const inner = loop as unknown as {
		_h: Ptr;
		_parkExited: Promise<void> | null;
		_failBackground(error: unknown): void;
	};
	const failure = new GlowcapError(INTERNAL, "driver loop failed");
	loop.start();
	// A status returned here, instead of a promise, is a call no release can overtake.
	assert(loopS.glowcap_driver_wake(inner._h) === OK, "the wake is still running inside the loop");
	const wake = parker.wake;
	let wakes = 0;
	parker.wake = () => {
		wakes++;
		wake.call(parker);
	};
	try {
		inner._failBackground(failure);
	} finally {
		parker.wake = wake;
	}
	assert(wakes === 1, "failure left the parker waiting on a released loop");
	let observed: unknown;
	try {
		await loop.close();
	} catch (error) {
		observed = error;
	}
	assert(observed === failure, "close lost the loop's failure");
	await inner._parkExited;
});

Deno.test("a close leaves the parker while steps keep draining the loop's descriptor", async () => {
	let slowest = 0;
	for (let round = 0; round < 20; round++) {
		const loop = DriverLoop.takeHost(new Host());
		loop.start();
		// Let the parker's poll start, so the close lands while it is in flight.
		await new Promise((resolve) => setTimeout(resolve, 5));
		const closing = performance.now();
		const closed = loop.close();
		// A step in the turn that follows reads whatever the close left on the descriptor.
		loop.scheduleStep();
		await closed;
		slowest = Math.max(slowest, performance.now() - closing);
	}
	assert(slowest < 500, `a close waited ${Math.round(slowest)} ms for the parker`);
});

Deno.test("a session the loop opened is not wrapped after the loop released it", async () => {
	for (const end of ["failure", "close"] as const) {
		const loop = DriverLoop.takeHost(new Host());
		const inner = loop as unknown as { _failBackground(error: unknown): void };
		const failure = new GlowcapError(INTERNAL, "driver loop failed");
		if (end === "failure") inner._failBackground(failure);
		else await loop.close();
		// The loop freed every session with itself, so a handle a dial resolved
		// with just before is no longer memory to wrap.
		let observed: unknown;
		try {
			loop.adoptSession(0x1000n);
		} catch (error) {
			observed = error;
		}
		assert(observed instanceof GlowcapError, `a released loop wrapped a session after its ${end}`);
		if (end === "failure") assert(observed === failure, "the refusal lost the loop's failure");
		await loop.close().catch(() => {});
	}
});

Deno.test("Host retirement invalidates the consumed handle before notifying session wrappers", async () => {
	for (const loopOwned of [false, true]) {
		const host = new Host();
		const owner = loopOwned ? DriverLoop.takeHost(host) : host;
		let notified = false;
		let ownerWasReleased = false;
		// A registry-only wrapper isolates the post-FFI notification boundary.
		// No protocol session is needed to observe the Host's handle validity.
		host.registerSession(host.raw, {
			retainPartnerAbort: () => {},
			ffiOwnerDidRelease: () => {
				notified = true;
				ownerWasReleased = host.released;
				return Promise.resolve();
			},
		} as Session);
		try {
			await owner.close();
			assert(notified, "Host teardown skipped its session wrapper");
			assert(
				ownerWasReleased,
				`the ${loopOwned ? "loop" : "Host"} exposed its consumed handle during notification`,
			);
		} finally {
			await owner.close().catch(() => {});
		}
	}
});

Deno.test("Host and loop close report failures raised during wrapper retirement", async () => {
	for (const loopOwned of [false, true]) {
		for (
			const failure of [
				new GlowcapError(INTERNAL, "wrapper retirement callback sentinel"),
				new Error("callback sentinel"),
				null,
				undefined,
				false,
				0,
				-0,
				NaN,
				"",
			]
		) {
			const host = new Host();
			const owner = loopOwned ? DriverLoop.takeHost(host) : host;
			host.registerSession(host.raw, {
				retainPartnerAbort: () => {},
				ffiOwnerDidRelease: () => {
					host.recordRetirementFailure(failure);
					return Promise.resolve();
				},
			} as Session);
			try {
				let caught = false;
				let observed: unknown;
				try {
					await owner.close();
				} catch (error) {
					caught = true;
					observed = error;
				}
				assert(host.released, "the callback failure interrupted Host release");
				assert(caught && Object.is(observed, failure), "the close barrier lost its callback failure");
				let repeatedCaught = false;
				let repeated: unknown;
				try {
					await owner.close();
				} catch (error) {
					repeatedCaught = true;
					repeated = error;
				}
				assert(repeatedCaught && Object.is(repeated, failure), "repeated close changed its callback failure");
			} finally {
				await owner.close().catch(() => {});
			}
		}
	}
});

Deno.test("Host and loop close retain callback and transport consequences", async () => {
	for (const loopOwned of [false, true]) {
		const host = new Host();
		const owner = loopOwned ? DriverLoop.takeHost(host) : host;
		const primary = new Error("retained writer sentinel");
		const callback = new Error("retirement callback sentinel");
		const transport = new Error("transport close sentinel");
		host.registerSession(host.raw, {
			retainPartnerAbort: () => {},
			ffiOwnerDidRelease: () => {
				host.recordRetirementFailure(primary);
				host.recordRetirementFailure(callback);
				return Promise.reject(transport);
			},
		} as Session);
		try {
			let observed: unknown;
			try {
				await owner.close();
			} catch (error) {
				observed = error;
			}
			assert(host.released && observed === primary, "close replaced its primary failure");
			const secondary = secondaryFailures(primary);
			assert(
				secondary.length === 2 && secondary.includes(callback) && secondary.includes(transport),
				"close lost a callback or transport consequence",
			);
		} finally {
			await owner.close().catch(() => {});
		}
	}
});

function releaseFailure(out: Uint8Array, code: number, name: Uint8Array): void {
	const record = new DataView(out.buffer, out.byteOffset);
	record.setInt32(L.DRIVER_FAILURE_PRIMARY_RESULT_OFF, code, true);
	L.setPtr(record, L.DRIVER_FAILURE_PRIMARY_NAME_OFF, ffi.pointerOf(name));
	L.setUsize(record, L.DRIVER_FAILURE_PRIMARY_NAME_LEN_OFF, name.length);
}

for (const refusal of ["returned", "thrown"]) {
	Deno.test(`a ${refusal} driver refusal waits for the next close before retrying`, async () => {
		const host = new Host();
		const loop = DriverLoop.takeHost(host);
		const name = new TextEncoder().encode("ReenteredHost");
		let attempts = 0;
		await replacing({
			glowcap_driver_release(handle: Ptr, out: Uint8Array) {
				if (++attempts !== 1) return real.glowcap_driver_release(handle, out);
				if (refusal === "thrown") throw new Error("release unavailable");
				releaseFailure(out, INVALID_ARGUMENT, name);
				return INVALID_ARGUMENT;
			},
		}, async () => {
			const first = await assertRejects(() => loop.close());
			const attemptsAtRefusal = attempts;
			const releasedAtRefusal = host.released;
			const second = await assertRejects(() => loop.requestClose());
			assert(first instanceof GlowcapError);
			assertEquals(first.code, refusal === "thrown" ? INTERNAL : INVALID_ARGUMENT);
			assert(attemptsAtRefusal === 1 && !releasedAtRefusal, "close retried its own refusal");
			assert(attempts === 2 && host.released, "the next close did not retire the driver");
			assertEquals(second, first);
		});
	});
}

Deno.test("a consumed loop close keeps native release, grace, and channel retirement failures", async () => {
	const host = new Host();
	const loop = DriverLoop.takeHost(host);
	const releaseName = "native release failed";
	const releaseText = new TextEncoder().encode(releaseName);
	const retirement = new Error("channel retirement failed");
	host.registerSession(host.raw, {
		retainPartnerAbort: () => {},
		ffiOwnerDidRelease: () => Promise.reject(retirement),
	} as Session);
	await replacing({
		glowcap_driver_lifecycle_state(handle: Ptr, out: Uint8Array) {
			const code = real.glowcap_driver_lifecycle_state(handle, out);
			const closed = new DataView(out.buffer, out.byteOffset).getUint32(0, true) === LIFECYCLE_CLOSED;
			return code === OK && closed ? TIMEOUT : code;
		},
		glowcap_driver_release(handle: Ptr, out: Uint8Array) {
			const result = real.glowcap_driver_release(handle, out);
			assert(result === OK, "the real driver release must consume ownership");
			releaseFailure(out, IO, releaseText);
			return -IO;
		},
	}, async () => {
		const failure: unknown = await loop.close({ pending: "finish", graceMs: 0 }).catch((error: unknown) => error);
		assert(host.released, "a consumed release left the wrapper live");
		assert(
			failure instanceof GlowcapError && failure.code === IO && failure.message.includes(releaseName),
			"close lost the native release failure",
		);
		const [grace, cleanup] = secondaryFailures(failure);
		assert(grace instanceof GlowcapError && grace.code === TIMEOUT, "close lost the spent grace");
		assert(cleanup === retirement, "close lost the channel retirement failure");
		assert(await loop.close().catch((error: unknown) => error) === failure, "repeated close changed the failure");
	});
});

Deno.test("Host and loop close join a channel unregistered during progress", async () => {
	for (const loopOwned of [false, true]) {
		const host = new Host();
		const owner = loopOwned ? DriverLoop.takeHost(host) : host;
		const raw = host.raw;
		const wrapper = { retainPartnerAbort: () => {}, ffiOwnerDidRelease: () => Promise.resolve() } as Session;
		host.registerSession(raw, wrapper);
		const failure = new Error("unregistered channel retirement sentinel");
		const retirement = Promise.reject(failure);
		void retirement.catch(() => {});
		try {
			const closing = owner.close();
			// Model a wrapper retiring while the close driver awaits progress.
			// Its physical close still needs an observer after leaving the registry.
			host.unregisterSession(raw, wrapper);
			host.trackSessionRetirement(retirement);
			let observed: unknown;
			try {
				await closing;
			} catch (error) {
				observed = error;
			}
			assert(host.released && observed === failure, "close lost the unregistered channel's outcome");
		} finally {
			await owner.close().catch(() => {});
		}
	}
});
