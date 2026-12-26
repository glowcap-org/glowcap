import {
	BINDING_BEHAVIOR_TASK_CAP,
	CLOSED,
	DESIGNATOR_SCHEME_ADDRESS,
	HOST_ACTION_NEED_GIFT_ID,
	INTERNAL,
	INVALID_ARGUMENT,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { runAction } from "../action.ts";
import { FetchFailed, GlowcapError, secondaryFailures, VowBroken } from "../errors.ts";
import { Host } from "../host.ts";
import { hostGc } from "../host/state.ts";
import { bareLocator, formatSturdyRef, parseSturdyRef } from "../locator.ts";
import { awaitMinted, finishFetch, type PromiseFactoryHandle, promiseFor, RemotePromise } from "../promise.ts";
import { type Channel, type LoopChannel, Session } from "../session.ts";
import { type Argument, Forward, Ref, refFromId } from "../value.ts";
import { assert, assertDeepEquals, assertEquals, assertRejects } from "../../test/assert.ts";
import { within } from "../../test/channel_pair.ts";
import { type Rig, withRig } from "../../test/ending_rig.ts";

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

/** A Host whose count of running told behaviors a test can set. */
class CountedHost extends Host {
	get toldRunning(): number {
		return this._toldRunning;
	}
	set toldRunning(count: number) {
		this._toldRunning = count;
	}
	turnLookups = 0;
	override turnSession(...args: Parameters<Host["turnSession"]>): Session | null {
		this.turnLookups++;
		return super.turnSession(...args);
	}
	readonly sentVerbs: (string | null)[] = [];
	override send(...call: Parameters<Host["send"]>): ReturnType<Host["send"]> {
		this.sentVerbs.push(call[1]);
		return super.send(...call);
	}
}

Deno.test("local sends break even when inspecting the thrown value would throw", async () => {
	await withRig(async ({ dialed }) => {
		const { proxy, revoke } = Proxy.revocable({}, {});
		revoke();
		const typed = new GlowcapError(INTERNAL, "typed");
		const actor = dialed.spawn((verb) => {
			if (verb === "proxy") throw proxy;
			if (verb === "typed") throw typed;
			return 7n;
		});
		const failure = await assertRejects(async () => await dialed.send(actor, "proxy"));
		assert(failure instanceof VowBroken);
		assertEquals(await assertRejects(async () => await dialed.send(actor, "typed")), typed);
		assertEquals(await dialed.send(actor, "again"), 7n);
	});
});

Deno.test("a tell past the running-behavior cap is refused before its behavior starts", async () => {
	const host = new CountedHost();
	// Stands in for all but one of a cap's worth of told behaviors still running.
	host.toldRunning = BINDING_BEHAVIOR_TASK_CAP - 1;
	try {
		const gate = Promise.withResolvers<void>();
		const started: (string | null)[] = [];
		const actor = host.spawn(async (verb) => {
			started.push(verb);
			if (verb === "wait") await gate.promise;
			if (verb === "fail") throw new Error("async sentinel");
			return 7n;
		});
		const proxy = host.spawn((_verb, args) => new Forward(actor, "forwarded", args));
		const thrower = host.spawn(() => {
			throw new Error("sync sentinel");
		});
		const sync = host.spawn((verb) => {
			started.push(verb);
			return null;
		});
		host.tell(actor, "wait");
		host.tell(actor, "refused");
		host.tell(sync, "refused sync");
		await host.kickActions();
		assertDeepEquals(started, ["wait"]);
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP);
		const failures = host.takeFailures();
		assert(
			failures.length === 2 &&
				failures.every((f) =>
					f.operation === "tell.behavior" && f.primaryResult === WOULD_BLOCK &&
					f.primaryMessage.includes("async behaviors are already running")
				),
			`the refused tells reported ${failures.map((f) => `${f.primaryResult}: ${f.primaryMessage}`).join()}`,
		);

		// An answered call has a caller to bound it, so the cap never refuses one.
		assertEquals(await host.send(actor, "answered"), 7n);
		assertEquals(await host.send(proxy, "any"), 7n);
		// The turn itself forwards, as it does below the cap. The Host sends nothing of its own.
		assertEquals(started.at(-1), "forwarded");
		assertDeepEquals(host.sentVerbs, ["answered", "any"]);
		await assertRejects(() => host.send(actor, "fail"), "async sentinel");
		await assertRejects(() => host.send(thrower, "any"), "sync sentinel");
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP);

		gate.resolve();
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(host.toldRunning, BINDING_BEHAVIOR_TASK_CAP - 1);
		host.tell(actor, "admitted");
		await host.kickActions();
		assertEquals(started.at(-1), "admitted");
	} finally {
		await host.close();
	}
});

// The peer handles this fetch after the tell, without entering another behavior.
async function afterTell(dialed: Session): Promise<void> {
	dialed.release(await within(dialed.fetch("service"), 2_000, "fetch after tell"));
}

Deno.test("a partner's tell past the running-behavior cap is recorded as would-block", async () => {
	const host = new CountedHost();
	await withRig(
		async ({ dialed, service }) => {
			host.toldRunning = BINDING_BEHAVIOR_TASK_CAP;
			const lookups = host.turnLookups;
			await dialed.tell(service, "note", []);
			await afterTell(dialed);
			assertEquals(host.turnLookups, lookups);
			host.toldRunning = 0;
			const records = host.takeFailures().map((f) => [f.operation, f.primaryResult, f.primaryMessage]);
			const refusal = new GlowcapError(
				WOULD_BLOCK,
				`${BINDING_BEHAVIOR_TASK_CAP} async behaviors are already running`,
			);
			assertDeepEquals(records, [["tell.behavior", WOULD_BLOCK, refusal.message]]);
		},
		undefined,
		undefined,
		host,
	);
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
	await assertRejectsCode(runAction(host, { kind: HOST_ACTION_NEED_GIFT_ID, ticket: 1n }), CLOSED);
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

Deno.test("a behavior runs as its Host's turn whichever verb runs it", async () => {
	// Each verb runs the queued tell before it returns, or leaves it to the next
	// drain. The behavior then tells and awaits as it would under any drain.
	const verbs: Record<string, (rig: Rig, far: Ref) => unknown> = {
		"the action drain": () => null,
		"Session.fetch": ({ accepted }) => accepted.fetch("inbox"),
		"Session.send": ({ accepted }, far) => accepted.send(far, "note", []),
		"Session.tell": ({ accepted }, far) => accepted.tell(far, "note", []),
		"Session.listen": ({ accepted }, far) => accepted.listen(far),
		"Host.send": ({ accepted }, far) => accepted.host.send(far, "note", []),
		"Host.tell": ({ accepted }, far) => accepted.host.tell(far, "note", []),
		"Session.breakFarPromises": ({ accepted }) => accepted.breakFarPromises("gone"),
		"Session.release": ({ accepted }, far) => {
			accepted.release(far);
			accepted.host.drainGc();
		},
		"Session.close": ({ accepted }) => accepted.close(),
	};
	for (const [verb, call] of Object.entries(verbs)) {
		await withRig(async (rig) => {
			const { host } = rig.accepted;
			rig.dialed.publish("inbox", () => null);
			const far = await rig.accepted.fetch("inbox");
			const heard = Promise.withResolvers<Argument>();
			const inbox = host.spawn((_verb, args) => {
				heard.resolve(args[0]);
				return null;
			});
			const relay = host.spawn((_verb, args) => {
				host.tell(inbox, "note", args);
				return Promise.resolve("relayed");
			});
			const relayed = host.send(relay, "relay", ["through"]);
			const called = Promise.allSettled([call(rig, far)]);
			assertEquals(await within(relayed, 2_000, `the async reply under ${verb}`), "relayed");
			assertEquals(await within(heard.promise, 2_000, `the tell under ${verb}`), "through");
			await called;
		});
	}
});

Deno.test("a told behavior that fails leaves one record", async () => {
	await withRig(async (rig) => {
		const { accepted, dialed } = rig;
		const { host } = accepted;
		const thrower = accepted.spawn(() => {
			throw new Error("it failed");
		});
		const rejecter = accepted.spawn(() => Promise.reject(new Error("it failed")));
		const forwarder = accepted.spawn(() => new Forward(thrower, "note", []));
		for (const [how, actor] of Object.entries({ thrower, rejecter, forwarder })) {
			host.publish(how, () => actor);
			const far = await dialed.send(await dialed.fetch(how), "get", []);
			assert(far instanceof Ref, `the ${how} did not cross`);
			const tells: Record<string, () => unknown> = {
				"Host.tell": () => host.tell(actor, "note", []),
				"a Session.tell in process": () => accepted.tell(actor, "note", []),
				"a partner's tell": () => dialed.tell(far, "note", []),
			};
			for (const [via, tell] of Object.entries(tells)) {
				await tell();
				await afterTell(dialed);
				const records = host.takeFailures().map((f) => `${f.operation}, ${f.layer}: ${f.primaryMessage}`);
				assertDeepEquals([how, via, records], [how, via, ["tell.behavior, application-observer: it failed"]]);
			}
		}
	});
});
