import * as tcp from "../../tcp/mod.ts";
import {
	BreakOrigin,
	BreakReason,
	DESIGNATOR_SCHEME_ADDRESS,
	INVALID_ARGUMENT,
	IO,
	LIFECYCLE_ACTIVE,
	LIFECYCLE_CLOSED,
	OK,
	releaseResultCode,
	releaseResultConsumed,
	RouteFailure,
	routeFailureFromCause,
} from "@glowcap/abi";
import { Connector } from "../transport.ts";
import { Kw, Sym, Tagged } from "../value.ts";
import { Host } from "../host.ts";
import { encodeCloseOptions, lifecycleClosed } from "../lifecycle.ts";
import { HANDSHAKE_TIMEOUT_MS } from "../pump.ts";
import { Runtime } from "../runtime.ts";
import { Context, recordCallerlessFailure, takeRuntimeFailures } from "../context.ts";
import { GlowcapError } from "../errors.ts";
import {
	bareLocator,
	designatorHostPort,
	encodePeerLocator,
	formatLocatorUri,
	formatPeerUri,
	formatSturdyRef,
	parseLocator,
	parseSturdyRef,
	withOwnedLocator,
} from "../locator.ts";
import { Session } from "../session.ts";
import { requireArchiveFingerprint } from "../internal/ffi/runtime.ts";
import { curlTransportArgs, HardFailError, requireSecureReleaseUrl } from "../internal/ffi/release_security.ts";
import { deferFinalizerRetry, pendingFinalizerRetryCount } from "../finalizer_retry.ts";
import { channelPair } from "../../test/channel_pair.ts";
import { alignedBlock } from "../../test/aligned_block.ts";
import { assert, assertRejects } from "../../test/assert.ts";

function unexpectedDial(): never {
	throw new Error("the connector should not have been called");
}

Deno.test("release ownership is independent of error class", () => {
	assert(releaseResultConsumed(OK), "success consumes ownership");
	assert(Object.is(releaseResultCode(OK), 0), "success must retain positive zero");
	for (const code of [INVALID_ARGUMENT, IO]) {
		assert(!releaseResultConsumed(code), "negative results retain ownership");
		assert(releaseResultConsumed(-code), "positive results consume ownership");
		assert(releaseResultCode(code) === code, "refusal changed its code");
		assert(releaseResultCode(-code) === code, "consumed failure changed its code");
	}
});

Deno.test("FFI lifecycle decoding rejects unknown states", () => {
	assert(!lifecycleClosed(LIFECYCLE_ACTIVE), "active was decoded as closed");
	assert(lifecycleClosed(LIFECYCLE_CLOSED), "closed was decoded as active");
	let refused = false;
	try {
		lifecycleClosed(0xffff_ffff);
	} catch (error) {
		refused = error instanceof Error && error.message.includes("unknown lifecycle state");
	}
	assert(refused, "unknown lifecycle state was normalized into progress");
});

Deno.test("locator text and integer hints survive the native boundary exactly", () => {
	const uri = formatPeerUri("tcp", "\uFEFFpeer🌱", new Map([["a", "one"], ["\uFEFFa", "\uFEFFtwo"]]));
	const peer = parseLocator(uri);
	assert(peer.designator === "\uFEFFpeer🌱");
	assert(peer.hints.get("a") === "one" && peer.hints.get("\uFEFFa") === "\uFEFFtwo");
	// The Swiss number is opaque, even when it is not UTF-8.
	const sturdy = parseSturdyRef(formatSturdyRef(peer, new Uint8Array([255]), "next"), "next");
	assert(sturdy.swissnum.length === 1 && sturdy.swissnum[0] === 255);
	peer.hints.set("min", -(1n << 63n));
	peer.hints.set("max", (1n << 63n) - 1n);
	peer.hints.set("bytes", new Uint8Array([255]));
	const copy = withOwnedLocator(peer, (owner) => owner.value());
	for (const [key, value] of peer.hints) {
		const hint = copy.hints.get(key);
		if (value instanceof Uint8Array) assert(hint instanceof Uint8Array && hint.length === 1 && hint[0] === 255);
		else assert(hint === value);
	}
});

Deno.test("empty hints normalize for URI export and stay distinct in signed locator records", () => {
	const empty = parseLocator("ocapn://demo.tcp?");
	const absent = parseLocator(formatLocatorUri(empty));
	assert(empty.hintWireForm === "map" && absent.hintWireForm === "boolean-false");
	assert(encodePeerLocator(empty).toString() !== encodePeerLocator(absent).toString());
});

Deno.test("locator inputs refuse invalid or lossy conversions as typed argument errors", () => {
	const peer = bareLocator("tcp", "host");
	const unknown = { ...peer, hintWireForm: "typo" } as unknown as typeof peer;
	const nonText = new Map([["n", 42n]]) as unknown as Map<string, string>;
	const integer = (value: bigint) =>
		withOwnedLocator({ ...peer, hintWireForm: "map", hints: new Map([["n", value]]) }, (owner) => owner.value());
	for (
		const [name, parse] of [
			["locator", () => parseLocator("")],
			["designator", () => designatorHostPort("")],
			["locator text", () => parseLocator("ocapn://%FF.tcp")],
			["hint text", () => parseLocator("ocapn://host.tcp?hint=%FF")],
			["designator surrogate", () => formatPeerUri("tcp", "\uD800")],
			["Swiss surrogate", () => formatSturdyRef(peer, "\uDC00", "next")],
			["Swiss length", () => formatSturdyRef(peer, 1 as unknown as Uint8Array, "next")],
			["non-text URI hint", () => formatPeerUri("tcp", "host", nonText)],
			["wire form", () => encodePeerLocator(unknown)],
			["peer wire form", () => formatLocatorUri(unknown)],
			["sturdyref wire form", () => formatSturdyRef(unknown, "s", "next")],
			["false with hints", () => formatLocatorUri({ ...peer, hints: new Map([["k", "v"]]) })],
			["low integer", () => integer(-(1n << 63n) - 1n)],
			["high integer", () => integer(1n << 63n)],
		] as const
	) {
		let refusal: unknown = null;
		try {
			parse();
		} catch (error) {
			refusal = error;
		}
		assert(refusal instanceof GlowcapError, `${name} did not return a typed refusal`);
		assert(refusal.code === INVALID_ARGUMENT, `${name} returned the wrong error code`);
	}
});

Deno.test("Host preserves distinct selectors, publication names and nested text through the ABI", async () => {
	await using host = new Host();
	const seen: (string | null)[] = [];
	const echo = host.spawn((verb, args) => {
		seen.push(verb);
		return args[0];
	});
	const names = ["", "pay", "\uFEFFpay", "\uFEFF", "\uFFFD", "🌱"];
	for (const name of names) {
		const reply = await host.send(echo, name, [new Tagged(name, [name, new Sym(name), new Kw(name)])]);
		assert(seen.pop() === name);
		assert(reply instanceof Tagged && reply.tag === name);
		const [text, sym, kw] = reply.value;
		assert(text === name && sym instanceof Sym && sym.value === name && kw instanceof Kw && kw.value === name);
	}
	await host.send(echo, null, [null]);
	assert(seen.pop() === null);
	for (const name of names.slice(1)) host.publish(name, () => null);
	for (const name of names.slice(1)) assert(host.unpublish(name));
});

Deno.test("malformed names cannot call, replace or remove a valid Host publication", async () => {
	await using host = new Host();
	let calls = 0;
	const target = host.spawn(() => {
		calls++;
	});
	host.publish("\uFFFD", () => null);
	for (const name of ["\uD800", "\uDC00"]) {
		for (
			const attempt of [
				() => host.unpublish(name),
				() => host.publish(name, () => null),
				() => host.send(target, name),
				() => host.send(target, "ok", [new Sym(name)]),
				() => host.send(target, "ok", [new Kw(name)]),
				() => host.send(target, "ok", [new Tagged(name, [])]),
			]
		) {
			let refused = false;
			try {
				await attempt();
			} catch (error) {
				refused = error instanceof GlowcapError && error.code === INVALID_ARGUMENT;
			}
			assert(refused);
		}
	}
	assert(calls === 0);
	assert(host.unpublish("\uFFFD"));
});

Deno.test("Host profiles use the generated coherent wire pairs", async () => {
	const glowcap = new Host(undefined, { profile: "glowcap", features: "full" });
	const interop = new Host(undefined, { profile: "interop", features: "baseline" });
	try {
		assert(glowcap.codec === "capnp" && glowcap.captpVersion === "next", "glowcap profile split its wire pair");
		assert(interop.codec === "syrup" && interop.captpVersion === "v1_0", "interop profile split its wire pair");
		let refused = false;
		try {
			new Host(undefined, { profile: "glowcap", codec: "syrup" });
		} catch (error) {
			refused = error instanceof GlowcapError && error.code === INVALID_ARGUMENT;
		}
		assert(refused, "a named Host profile accepted a conflicting codec");
	} finally {
		await glowcap.close();
		await interop.close();
	}
});

Deno.test("archive fingerprints refuse stale callable surfaces before use", () => {
	requireArchiveFingerprint(
		{ glowcap_test_archive_fingerprint: () => 0x1234n },
		{ symbol: "glowcap_test_archive_fingerprint", expected: 0x1234n, archive: "test" },
	);
	let refused = false;
	try {
		requireArchiveFingerprint(
			{ glowcap_test_archive_fingerprint: () => 0x5678n },
			{ symbol: "glowcap_test_archive_fingerprint", expected: 0x1234n, archive: "test" },
		);
	} catch (error) {
		refused = error instanceof Error && error.message.includes("callable surface does not match");
	}
	assert(refused, "stale callable surface was admitted");
});

Deno.test("release downloads enforce the shared transport policy", () => {
	requireSecureReleaseUrl("https://example.invalid/releases", false);
	let refusal: unknown = null;
	try {
		requireSecureReleaseUrl("http://example.invalid/releases", false);
	} catch (error) {
		refusal = error;
	}
	assert(refusal instanceof HardFailError, "an insecure release URL did not fail closed");
	assert(refusal.name === "HardFailError", "the archive resolver changed its failure contract");
	requireSecureReleaseUrl("http://example.invalid/releases", true);
	assert(
		curlTransportArgs("https://example.invalid/archive", true).join(" ") === "--proto =https --tlsv1.2",
		"the insecure escape weakened an HTTPS download",
	);
	assert(
		curlTransportArgs("http://example.invalid/archive", true).length === 0,
		"the explicit insecure escape retained contradictory curl TLS flags",
	);
});

Deno.test("a Host keeps the memory limit it is given", async () => {
	const host = new Host();
	assert(host.memoryLimit() === null, "a new Host had a memory limit");
	const before = host.memoryAllocated();
	host.publish("counted", () => null);
	assert(host.memoryAllocated() > before, "publishing allocated nothing the Host counts");
	for (const refused of [1, 0, -1, 1.5]) {
		let code: number | null = null;
		try {
			host.setMemoryLimit(refused);
		} catch (error) {
			if (GlowcapError.is(error)) code = error.code;
		}
		assert(code === INVALID_ARGUMENT, `a memory limit of ${refused} was accepted`);
		assert(host.memoryLimit() === null, "a refused memory limit changed the Host");
	}
	const least = host.leastMemoryLimit();
	host.setMemoryLimit(least);
	assert(host.memoryLimit() === least, "the least limit the Host reports was not taken");
	const roomy = 64 * 1024 * 1024;
	host.setMemoryLimit(roomy);
	assert(host.memoryLimit() === roomy, "the Host did not keep its memory limit");
	host.setMemoryLimit(null);
	assert(host.memoryLimit() === null, "the memory limit was not removed");
	host.setMemoryPatience(250);
	host.setMemorySessionFloor(16 * 1024);
	for (const refused of [-1, 1.5, 2 ** 32]) {
		let code: number | null = null;
		try {
			host.setMemorySessionFloor(refused);
		} catch (error) {
			if (GlowcapError.is(error)) code = error.code;
		}
		assert(code === INVALID_ARGUMENT, `a session floor of ${refused} was accepted`);
	}
	for (const refused of [-1, 0, 1.5, 2 ** 32]) {
		let code: number | null = null;
		try {
			host.setMemoryPatience(refused);
		} catch (error) {
			if (GlowcapError.is(error)) code = error.code;
		}
		assert(code === INVALID_ARGUMENT, `memory patience of ${refused} was accepted`);
	}
	await host.close();
});

Deno.test("Host session limits carry independent transient and durable byte budgets", async () => {
	const host = new Host();
	host.setSessionLimits({
		maxFrameBytes: 64 * 1024,
		outboundHighWaterBytes: 128 * 1024,
		maxRetainedSentAnswerBytes: 8 * 1024 * 1024,
	});
	host.setIngressLimits({ maxPendingTurns: 4096, maxPendingBytes: 1024 * 1024, maxChunkBytes: 128 * 1024 });
	let refused = false;
	try {
		host.setSessionLimits({ maxRetainedSentAnswerBytes: -1 });
	} catch (error) {
		refused = error instanceof Error && error.message.includes("non-negative");
	}
	assert(refused, "a negative durable-answer budget crossed the FFI boundary");
	await host.close();
});

Deno.test("callerless failure without a surviving Context reaches the process seam", () => {
	takeRuntimeFailures();
	recordCallerlessFailure(null, {
		layer: "binding",
		scope: "process",
		operation: "driver-loop.finalizer.release",
		primaryName: "DriverLoopReleaseRefused",
		primaryResult: -5,
		primaryMessage: "release refused",
	});
	const failures = takeRuntimeFailures();
	assert(failures.length === 1, "callerless failure disappeared");
	assert(failures[0].operation === "driver-loop.finalizer.release", "operation identity changed");
	assert(failures[0].primaryMessage === "release refused", "failure detail changed");
});

Deno.test("public Host boundaries retry one claimed finalizer batch without spinning", async () => {
	let attempts = 0;
	const attemptCount = () => attempts;
	const retry = () => {
		attempts++;
		if (attempts === 1) deferFinalizerRetry(retry);
	};
	deferFinalizerRetry(retry);
	const host = new Host();
	assert(attemptCount() === 1, "one boundary retried a refusal more than once");
	assert(pendingFinalizerRetryCount() === 1, "a repeated refusal lost its owner");
	host.drainParkedReleases();
	assert(attemptCount() === 2, "the next public boundary did not retry the retained release");
	assert(pendingFinalizerRetryCount() === 0, "a successful retry stayed retained");
	await host.close();
});

Deno.test("allocator callback exceptions stay inside the Context boundary", () => {
	takeRuntimeFailures();
	let allocationRefused = false;
	try {
		Context.withAllocator({
			alloc() {
				throw new Error("allocator refused");
			},
			free() {},
		});
	} catch {
		allocationRefused = true;
	}
	assert(allocationRefused, "null allocator result did not refuse Context construction");
	let failures = takeRuntimeFailures();
	assert(failures.length === 1, "allocator exception disappeared");
	assert(failures[0].operation === "context.allocator.alloc", "allocator operation identity changed");
	assert(failures[0].primaryMessage === "allocator refused", "allocator detail changed");

	const context = Context.withAllocator({
		alloc(size, alignment) {
			return alignedBlock(size, alignment);
		},
		free() {
			throw new Error("free refused");
		},
	});
	context.release();
	failures = takeRuntimeFailures();
	assert(failures.length >= 1, "free exception disappeared");
	assert(failures[0].operation === "context.allocator.free", "free operation identity changed");
	assert(failures[0].primaryMessage === "free refused", "free detail changed");
});

Deno.test("Runtime forwards the handshake budget and borrows overrides for one dial", async () => {
	const operation = { transports: ["test"], data: Uint8Array.of(1, 2, 3) };
	const partner = bareLocator("test", "peer");
	for (const [budget, expected] of [[undefined, HANDSHAKE_TIMEOUT_MS], [null, null], [0, null], [42, 42]] as const) {
		const reached = new Error("dial reached connector");
		let calls = 0;
		const connector = new Connector(["test"], (host, _locator, request) => {
			assert(host === runtime.host, "Runtime replaced its Host between dials");
			assert(request.handshakeTimeoutMs === expected, "Runtime changed the handshake budget");
			assert(request.transportOptions === (calls === 0 ? operation.data : undefined), "wrong dial override");
			calls++;
			return Promise.reject(reached);
		});
		const runtime = await Runtime.open({
			connectors: [connector],
			codec: "capnp",
			handshakeTimeoutMs: budget,
		});
		try {
			assert(runtime.host.codec === "capnp", "connector-backed Runtime lost its configured codec");
			assert(await assertRejects(() => runtime.connect(partner, { transport: operation })) === reached);
			assert(await assertRejects(() => runtime.connect(partner)) === reached);
			assert(calls === 2, "Runtime did not reuse the connector for both dials");
		} finally {
			await runtime.close();
		}
		assert(runtime.host.connectorFor("test") == null, "Runtime teardown retained connector authority");
	}
});

Deno.test("Host connector installation is transactional", async () => {
	const host = new Host();
	const first = new Connector(["first"], unexpectedDial);
	const conflicting = new Connector(["second", "first"], unexpectedDial);
	let failed = false;
	try {
		host.installConnectors([first, conflicting]);
	} catch {
		failed = true;
	}
	assert(failed, "conflicting connector composition was accepted");
	assert(
		host.connectorFor("first") == null,
		"failed composition partially installed a connector",
	);
	assert(
		host.connectorFor("second") == null,
		"failed composition partially installed a connector",
	);
	await host.close();
});

Deno.test("an invalid Runtime close leaves admission open", async () => {
	const [dial, accept] = channelPair(4096);
	const connector = new Connector(
		["tcp"],
		(host, locator, request) =>
			Session.establishDialedLocator(host, locator, dial, request.handshakeTimeoutMs, null, request),
	);
	await using peer = new Host();
	await using runtime = await Runtime.open({ connectors: [connector] });
	// @ts-expect-error A JavaScript caller can omit the required grace period.
	const error = await assertRejects(() => runtime.close({ pending: "finish" }));
	assert(error instanceof GlowcapError && error.code === INVALID_ARGUMENT);
	const designator = "127.0.0.1:9014";
	await Promise.all([
		Session.establishAccepted(peer, {
			transport: "tcp",
			designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
			serverDesignator: designator,
			channel: accept,
			verifiedChannelKey: null,
		}, HANDSHAKE_TIMEOUT_MS),
		runtime.connect(bareLocator("tcp", designator)),
	]);
});

Deno.test("a byte-fed Runtime without the connector reports the typed cause", async () => {
	const runtime = await Runtime.open({
		connectors: [new Connector(["test"], unexpectedDial)],
	});
	let refused: unknown = null;
	try {
		await runtime.connect(parseLocator("ocapn://127.0.0.1%3A1.tcp"));
	} catch (error) {
		refused = error;
	}
	assert(refused instanceof GlowcapError, "a transport no connector serves was not refused");
	assert(refused.code === INVALID_ARGUMENT, "the refusal changed its code");
	assert(
		routeFailureFromCause(refused.breakCause) === RouteFailure.TransportUnavailable,
		"the refusal lost its transport-unavailable cause",
	);
	await runtime.close();
});

Deno.test("finite close grace preserves the C field representation", () => {
	encodeCloseOptions({ pending: "finish", graceMs: 0xffff_ffff });
	let failed = false;
	try {
		encodeCloseOptions({ pending: "finish", graceMs: 0x1_0000_0000 });
	} catch {
		failed = true;
	}
	assert(failed, "close accepted a finite grace outside its C field");
});

Deno.test("a failed provider setup leaves an adopted Host retryable", async () => {
	const host = new Host();
	let reads = 0;
	const failure = new Error("provider setup failed");
	const refused = await assertRejects(() =>
		Runtime.open({
			get adoptHost() {
				reads++;
				return host;
			},
			providers: [{
				install() {
					throw failure;
				},
			}],
		})
	);
	assert(refused === failure, "provider setup failure was lost");
	assert(reads === 1, "Runtime consulted the caller again to determine ownership");
	assert(host.driverLoop != null, "failed setup detached the adopted loop");

	const retry = await Runtime.open({ adoptHost: host, providers: [tcp.provider({ profiles: [tcp.plain] })] });
	assert(host.driverLoop != null, "provider retry replaced the adopted Host");
	await retry.close();
});

Deno.test("Host enliven retains missing connector provenance through its DIAL action", async () => {
	const host = new Host();
	try {
		const [outcome] = await Promise.allSettled([host.enliven("ocapn://127.0.0.1%3A1.tcp/s/c3Zj")]);
		assert(
			outcome.status === "rejected" && outcome.reason instanceof GlowcapError,
			"missing connector did not settle",
		);
		assert(
			outcome.reason.breakCause.origin === BreakOrigin.Local &&
				outcome.reason.breakCause.reason === BreakReason.TransportUnavailable,
			"missing connector lost its cause",
		);
		assert(outcome.reason.isExporterUnreachable(), "unsupported route is still unreachable");
		assert(outcome.reason.message.split("ExporterUnreachable").length === 2, "route label rendered more than once");
	} finally {
		await host.close();
	}
});

async function connectorRejectionSettles(rejection: unknown): Promise<void> {
	const host = new Host();
	const started = Promise.withResolvers<void>();
	const failing = Promise.withResolvers<Session>();
	let attempts = 0;
	host.installConnectors([
		new Connector(["tcp"], () => {
			attempts++;
			started.resolve();
			return failing.promise;
		}),
	]);
	try {
		const locator = bareLocator("tcp", "127.0.0.1:9012");
		const first = host.fetchAt(locator, "first");
		await started.promise;
		const settled = Promise.allSettled([first, host.fetchAt(locator, "second")]);
		const closed = host.close({ pending: "finish", graceMs: 2_000 });
		failing.reject(rejection);
		for (const result of await settled) {
			assert(result.status === "rejected" && result.reason instanceof GlowcapError, "dial did not reject");
			assert(result.reason.isExporterUnreachable(), "dial lost its connector failure");
		}
		await closed;
		assert(attempts === 1, "joined waiters dialed twice");
	} finally {
		await host.close();
	}
}

Deno.test("a connector rejection that cannot print settles joined dials during finish", async () => {
	await connectorRejectionSettles(Object.create(null));
	await connectorRejectionSettles(Object.assign(new Error(), { message: Object.create(null) }));
});
