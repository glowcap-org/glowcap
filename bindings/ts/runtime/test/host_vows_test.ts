import { CLOSED, DESIGNATOR_SCHEME_ADDRESS, HOST_ACTION_NEED_GIFT_ID, INTERNAL, INVALID_ARGUMENT } from "@glowcap/abi";
import { runAction } from "../action.ts";
import { FetchFailed, GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { hostGc } from "../host/state.ts";
import { bareLocator, formatSturdyRef, parseSturdyRef } from "../locator.ts";
import { awaitMinted, finishFetch, type PromiseFactoryHandle, promiseFor, RemotePromise } from "../promise.ts";
import { type Channel, type LoopChannel, Session } from "../session.ts";
import { Ref, refFromId } from "../value.ts";
import { assert, assertDeepEquals, assertEquals, assertRejects } from "../../test/assert.ts";

async function assertRejectsCode(promise: Promise<unknown>, code: number): Promise<void> {
	const error = await assertRejects(() => promise);
	assert(error instanceof GlowcapError, "rejection was not a GlowcapError");
	assert(error.code === code, `expected ${code}, got ${error.code}`);
}

Deno.test("reply GC selects far and listen outcomes before observation", async () => {
	for (const pipelineable of [true, false]) {
		const selected: bigint[] = [];
		const handle: PromiseFactoryHandle = {
			ptr: 0n,
			hostRaw: 0n,
			hostOwner: { trackVowOutcome: (vow) => selected.push(vow), discardGcArgument() {} },
			vowMinted() {},
			attend() {},
			awaitVow: () => Promise.resolve(null),
			kickActions: () => Promise.resolve(),
			parkVowRelease() {},
			trackVow() {},
			scheduleProgress() {},
		};
		const pending = promiseFor(handle, 7n, pipelineable);
		assert(pending.withGc() === pending, "tracking replaced the promise");
		assert(selected.length === 1 && selected[0] === 7n, "tracking selected the wrong outcome");
		assert(await pending === null, "tracking changed the result");
		let refused: unknown = null;
		try {
			pending.withGc();
		} catch (error) {
			refused = error;
		}
		assert(refused instanceof GlowcapError && refused.code === INVALID_ARGUMENT, "late selection was silent");
	}
});

Deno.test("reply GC preserves refused and expired outcomes", async () => {
	const failure = new GlowcapError(INTERNAL, "original failure");
	const refused = RemotePromise.failed(failure).withGc();
	assert(await assertRejects(() => refused) === failure, "tracking changed an immediate failure");
	const host = new Host();
	try {
		host.trackVowOutcome(9n);
		await assertRejectsCode(host.awaitVow(9n), CLOSED);
		host.vowMinted(11n);
		host.settleVow(11n, { err: failure });
		host.trackVowOutcome(11n);
		assert(await assertRejects(() => host.awaitVow(11n)) === failure, "tracking changed a settled failure");
	} finally {
		await host.close();
	}
});

Deno.test("failed reply tracking rejects early and late waiters and returns the entire batch", async () => {
	await using host = new Host();
	const gc = hostGc(host);
	const failure = new Error("registration refused");
	const track = gc.trackRef.bind(gc);
	gc.trackRef = (ref) => {
		track(ref);
		if (ref.id === 19n) throw failure;
		return ref;
	};
	for (const late of [false, true]) {
		const args = [refFromId(17n), [refFromId(19n), refFromId(17n)]];
		host.vowMinted(11n, true);
		if (late) host.settleVow(11n, { ok: args });
		assertEquals(gc.pending.length, 0);
		const waiter = host.awaitVow(11n);
		if (!late) host.settleVow(11n, { ok: args });
		assertDeepEquals(gc.pending.splice(0).map(Number), [17, 19, 17]);
		assert(await assertRejects(() => waiter) === failure, "tracking failure was lost");
	}
});

Deno.test("fetch cleanup failure remains secondary to invalid native result", () => {
	const cleanup = new Error("tracking refused");
	let failed: unknown = null;
	try {
		finishFetch([], "fetch", {
			discardGcArgument() {
				throw cleanup;
			},
		});
	} catch (error) {
		failed = error;
	}
	assert(failed instanceof FetchFailed, "cleanup replaced the fetch failure");
	assert(secondaryFailures(failed)[0] === cleanup, "the exact cleanup failure was lost");
});

Deno.test("Host vow table evicts unobserved outcomes only when the live FIFO is full", async () => {
	const host = new Host();
	try {
		for (let vow = 0n; vow < 4096n; vow++) {
			host.vowMinted(vow);
			host.settleVow(vow, { ok: null });
		}
		await assertRejectsCode(host.awaitVow(0n), CLOSED);
		for (let vow = 3073n; vow < 4096n; vow++) {
			if (vow % 2n === 0n) host.abandonVow(vow);
			else await host.awaitVow(vow);
		}
		host.vowMinted(4096n);
		host.settleVow(4096n, { ok: null });
		assert(await host.awaitVow(3072n) === null, "observed or abandoned outcomes displaced a live reply");
	} finally {
		await host.close();
	}
});

Deno.test("Host vow table keeps terminal failure for late loop observers", async () => {
	const host = new Host();
	try {
		host.vowMinted(7n);
		const failure = new GlowcapError(INTERNAL, "driver loop failed");

		host.failPendingVows(failure);

		await assertRejectsCode(host.awaitVow(7n), INTERNAL);
	} finally {
		await host.close();
	}
});

Deno.test("abandoning a public promise drops its pending completion row", async () => {
	const host = new Host();
	try {
		host.vowMinted(11n);
		host.abandonVow(11n);
		await assertRejectsCode(host.awaitVow(11n), CLOSED);
	} finally {
		await host.close();
	}
});

Deno.test("promise adoption parks FFI release at every post-mint failure", () => {
	for (const failing of ["mint", "attend", "schedule", "track"] as const) {
		const failure = new Error(failing);
		const parked: bigint[] = [];
		const handle: PromiseFactoryHandle = {
			ptr: 0n,
			hostRaw: 0n,
			hostOwner: { trackVowOutcome() {}, discardGcArgument() {} },
			vowMinted: () => {
				if (failing === "mint") throw failure;
			},
			attend: () => {
				if (failing === "attend") throw failure;
			},
			awaitVow: () => Promise.resolve(null),
			kickActions: () => Promise.resolve(),
			parkVowRelease: (vow: bigint) => parked.push(vow),
			scheduleProgress: () => {
				if (failing === "schedule") throw failure;
			},
			trackVow: () => {
				if (failing === "track") throw failure;
			},
		};

		let observed: unknown = null;
		try {
			promiseFor(handle, 19n);
		} catch (error) {
			observed = error;
		}
		assert(observed === failure, `${failing}: adoption replaced its failure`);
		assert(parked.length === 1 && parked[0] === 19n, `${failing}: FFI vow was not released`);
	}
});

/** A Host that keeps no session, so a test can adopt one over a made-up
 * handle and still close the Host. */
class RegistrylessHost extends Host {
	override registerSession(): void {}
}

Deno.test("send admission preserves the exact failure through every dependent handle", async () => {
	const cause = new Error("scheduler refused progress");
	for (const failure of [new Error("admission failed", { cause }), { cause }, null, undefined]) {
		const host = new RegistrylessHost();
		host.drainGc = () => {
			throw failure;
		};
		const session = Session.adoptLoopSession(1n, host, {} as LoopChannel);
		// Admission must return a handle even for a non-Error raised value. No
		// argument projection or FFI effect can happen after this refusal.
		const pending = session.send(refFromId(1n), "get");
		const dependent = pending.untag("row").index(0).get("value");
		const nextHost = new RegistrylessHost();
		const next = Session.adoptLoopSession(2n, nextHost, {} as LoopChannel);
		const pipelined = next.send(pending, "get");
		for (const handle of [pending, dependent, pipelined]) {
			const observed = await handle.then(
				() => ({ ok: true as const }),
				(error: unknown) => ({ ok: false as const, error }),
			);
			assert(!observed.ok && observed.error === failure, "send replaced the originating failure");
		}
		host.drainGc = () => {};
		await host.close();
		await nextHost.close();
	}
});

for (const mode of ["minted", "remote"] as const) {
	for (const progress of ["reject", "throw", "late"] as const) {
		Deno.test(`${mode} vow observation owns settlement after progress ${progress}`, async () => {
			const failure = new GlowcapError(CLOSED, "session closing");
			const { promise: settled, reject: rejectSettlement } = Promise.withResolvers<null>();
			const unhandled: Promise<unknown>[] = [];
			const record = (event: PromiseRejectionEvent) => {
				event.preventDefault();
				unhandled.push(event.promise);
			};
			const parked: bigint[] = [];
			const handle: PromiseFactoryHandle = {
				ptr: 0n,
				hostRaw: 0n,
				hostOwner: { trackVowOutcome() {}, discardGcArgument() {} },
				vowMinted() {},
				attend() {},
				awaitVow: () => settled,
				kickActions: () => {
					if (progress === "late") setTimeout(() => rejectSettlement(failure), 0);
					else rejectSettlement(failure);
					if (progress === "throw") throw failure;
					return Promise.reject(failure);
				},
				parkVowRelease: (vow) => parked.push(vow),
				scheduleProgress() {},
				trackVow() {},
			};
			globalThis.addEventListener("unhandledrejection", record);
			try {
				const observed = mode === "minted" ? awaitMinted(handle, 31n, false) : promiseFor(handle, 31n);
				const failures = await Promise.allSettled([observed, observed.then((value) => value)]);
				assert(
					failures.every((outcome) => outcome.status === "rejected" && outcome.reason === failure),
					`${mode}: observation replaced the primary failure`,
				);
				await new Promise((resolve) => setTimeout(resolve, 0));
				assert(
					!unhandled.includes(settled),
					`${mode}: native vow settlement was orphaned after progress failed`,
				);
				assert(unhandled.length === 0, `${mode}: an internal observation escaped`);
				assert(parked.length === (mode === "minted" ? 1 : 0), `${mode}: vow release ownership changed`);
			} finally {
				globalThis.removeEventListener("unhandledrejection", record);
			}
		});
	}
}

Deno.test("vow observation drives progress before waiting for a successful settlement", async () => {
	const { promise: settled, resolve: resolveSettlement } = Promise.withResolvers<null>();
	const { promise: progress, resolve: releaseProgress } = Promise.withResolvers<void>();
	const { promise: didKick, resolve: kicked } = Promise.withResolvers<void>();
	const handle = {
		ptr: 0n,
		hostOwner: { discardGcArgument() {} },
		vowMinted() {},
		attend() {},
		awaitVow: () => settled,
		kickActions: () => {
			resolveSettlement(null);
			kicked();
			return progress;
		},
		parkVowRelease() {},
	};
	let completed = false;
	const result = awaitMinted(handle, 37n, false).then((value) => {
		completed = true;
		return value;
	});
	await didKick;
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(!completed, "settlement returned before its required progress completed");
	releaseProgress();
	assert(await result === null, "the driven settlement changed its value");
});

for (const first of ["settlement", "progress"] as const) {
	Deno.test(`vow observation keeps progress failure authority when ${first} fails first`, async () => {
		const settlementFailure = new Error("remote settlement failed");
		const progressFailure = new Error("local progress failed");
		const { promise: settled, reject: rejectSettlement } = Promise.withResolvers<null>();
		const { promise: progress, reject: rejectProgress } = Promise.withResolvers<void>();
		const handle = {
			ptr: 0n,
			hostOwner: { discardGcArgument() {} },
			vowMinted() {},
			attend() {},
			awaitVow: () => settled,
			kickActions: () => progress,
			parkVowRelease() {},
		};
		let completed = false;
		const observed = Promise.allSettled([awaitMinted(handle, 41n, false)]).then((outcomes) => {
			completed = true;
			return outcomes;
		});
		if (first === "settlement") {
			rejectSettlement(settlementFailure);
			await new Promise((resolve) => setTimeout(resolve, 0));
			assert(!completed, "settlement rejection bypassed required progress");
			rejectProgress(progressFailure);
		} else {
			rejectProgress(progressFailure);
		}
		const [outcome] = await observed;
		assert(
			outcome.status === "rejected" && outcome.reason === progressFailure,
			"progress failure identity changed",
		);
		if (first === "progress") rejectSettlement(settlementFailure);
		await new Promise((resolve) => setTimeout(resolve, 0));
	});
}

Deno.test("vow rejection waits for successful progress before escaping", async () => {
	const failure = new Error("remote settlement failed");
	const { promise: progress, resolve: releaseProgress } = Promise.withResolvers<void>();
	const handle = {
		ptr: 0n,
		hostOwner: { discardGcArgument() {} },
		vowMinted() {},
		attend() {},
		awaitVow: () => Promise.reject(failure),
		kickActions: () => progress,
		parkVowRelease() {},
	};
	let completed = false;
	const observed = Promise.allSettled([awaitMinted(handle, 43n, false)]).then((outcomes) => {
		completed = true;
		return outcomes;
	});
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(!completed, "vow rejection escaped while progress remained parked");
	releaseProgress();
	const [outcome] = await observed;
	assert(outcome.status === "rejected" && outcome.reason === failure, "settlement failure identity changed");
});

Deno.test("an invalid Host close leaves the Host open", async () => {
	const host = new Host();
	// A JavaScript caller can leave out what the type requires.
	const options = JSON.parse('{"pending":"finish"}');
	const refused = await assertRejects(() => host.close(options));
	assert(refused instanceof GlowcapError && refused.code === INVALID_ARGUMENT, "invalid close was not refused");
	// Only a Host that is closing answers for how a session ended.
	host.recordRetirementFailure(new Error("a session ended late"));
	await host.close();
});

Deno.test("an inspected Host prints neither its seed nor a durable name", async () => {
	const host = new Host(new Uint8Array(32).fill(167));
	try {
		const swiss = host.publishDurable(() => null);
		const printed = Deno.inspect(host, { depth: 8, iterableLimit: 1_000 });
		assert(!printed.includes("167, 167"), "an inspected Host prints its identity seed");
		assert(!printed.includes(swiss), "an inspected Host prints a durable publication's name");
	} finally {
		await host.close();
	}
});

Deno.test("an inspected sturdyref names its locator and not its swissnum", () => {
	const swissnum = new Uint8Array(24).fill(167);
	const uri = formatSturdyRef(bareLocator("onion", "service"), swissnum, "next");
	const parsed = parseSturdyRef(uri, "next");
	assertDeepEquals([...parsed.swissnum], [...swissnum]);
	for (const printed of [Deno.inspect(parsed), JSON.stringify(parsed)]) {
		assert(printed.includes("service"), `a printed sturdyref lost its locator: ${printed}`);
		assert(!/167|swissnum/.test(printed), "a printed sturdyref carries its swissnum");
	}
});

Deno.test("a released Host refuses a gift id", async () => {
	const host = new Host();
	await host.close();
	try {
		runAction(host, { kind: HOST_ACTION_NEED_GIFT_ID, ticket: 1n });
		throw new Error("released Host accepted a gift id");
	} catch (error) {
		assert(error instanceof GlowcapError && error.code === CLOSED);
	}
	assertEquals(host.takeFailures().length, 0);
});

/** Dial `exporter` from `host` over an in-memory stream, and fetch its "cap". */
async function fetchCap(host: Host, exporter: Host, designator: string): Promise<[Session, Ref]> {
	const unbounded = { highWaterMark: Infinity };
	const end = (inbound: ReadableStream<Uint8Array>, outbound: WritableStream<Uint8Array>): Channel => {
		const reader = inbound.getReader();
		const writer = outbound.getWriter();
		return {
			read: async () => (await reader.read()).value ?? null,
			write: (data) => writer.write(data.slice()),
			close: async () => {
				await writer.close().catch(() => {});
				await reader.cancel();
			},
		};
	};
	const up = new TransformStream<Uint8Array, Uint8Array>({}, unbounded, unbounded);
	const down = new TransformStream<Uint8Array, Uint8Array>({}, unbounded, unbounded);
	exporter.publish("cap", () => null);
	const [accepted, dialed] = await Promise.all([
		Session.establishAccepted(exporter, {
			transport: "tcp",
			designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
			serverDesignator: designator,
			channel: end(up.readable, down.writable),
			verifiedChannelKey: null,
		}, 5_000),
		Session.establishDialedLocator(
			host,
			bareLocator("tcp", designator),
			end(down.readable, up.writable),
			5_000,
			null,
		),
	]);
	for (const session of [accepted, dialed]) void session.serve().catch(() => {});
	return [dialed, await dialed.fetch("cap")];
}

Deno.test("a gift id that cannot be drawn is journaled by the C Host", async () => {
	const [gifter, exporter, recipient] = [new Host(), new Host(), new Host()];
	const draw = crypto.getRandomValues;
	try {
		const [, gift] = await fetchCap(gifter, exporter, "127.0.0.1:9021");
		const [session, target] = await fetchCap(gifter, recipient, "127.0.0.1:9022");
		crypto.getRandomValues = () => {
			throw new Error("entropy unavailable");
		};
		// A tell has no answer to break, so the failure has only the journal.
		await session.tell(target, "keep", [gift]);
		await gifter.kickActions();
		const failures = gifter.takeFailures();
		assertDeepEquals(failures.map((f) => [f.operation, f.layer, f.primaryName]), [
			["handoff.gift", "core", "EntropyUnavailable"],
		]);
	} finally {
		crypto.getRandomValues = draw;
		for (const host of [gifter, exporter, recipient]) await host.close().catch(() => {});
	}
});
