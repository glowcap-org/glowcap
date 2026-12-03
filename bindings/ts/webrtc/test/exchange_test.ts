/// <reference lib="dom" />

// One bring-up's ownership of the session it opened, over a fake peer
// connection. A bring-up that fails after the handshake closes that session
// instead of handing it out or dropping it.

import { CLOSED } from "@glowcap/abi";
import { GlowcapError, Host, secondaryFailures, Session } from "@glowcap/runtime";
import { bringUp, mintExchange, type Negotiation, type PeerOptions, type SignalingTarget } from "../exchange.ts";
import { assert, assertEquals } from "../../test/assert.ts";
import { fakeChannel, installFakePeerConnection } from "./fake_peer_connection.ts";

const TARGET: SignalingTarget = { designator: "b".repeat(64), introducer: null };

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

function fakeHost(record: (operation: string, error: unknown) => void = () => {}): Host {
	return Object.create(Host.prototype, { recordCallerlessBindingFailure: { value: record } });
}

function trackedSession(rollback: () => void | Promise<void> = () => {}): { session: Session; closes: () => number } {
	let closes = 0;
	const session: Session = Object.create(Session.prototype, {
		closeTransport: {
			value: () => {
				closes += 1;
				return rollback();
			},
		},
	});
	return { session, closes: () => closes };
}

function answering(establish: Negotiation["establish"]): Negotiation {
	return { offerer: false, negotiate: () => Promise.resolve(), establish };
}

async function failureOf(pending: Promise<unknown>): Promise<unknown> {
	try {
		await pending;
	} catch (error) {
		return error;
	}
	throw new Error("the bring-up handed out its session");
}

Deno.test("an already cancelled WebRTC exchange does not request ICE credentials", async () => {
	const unexpected = (): never => {
		throw new Error("the cancelled exchange started an effect");
	};
	const error = await failureOf(bringUp(
		fakeHost(),
		{ candidate: unexpected, onCandidate: unexpected },
		mintExchange(),
		TARGET,
		{ iceServers: unexpected },
		AbortSignal.abort(),
		"webrtc accept",
		answering(unexpected),
	));
	assert(error instanceof GlowcapError && error.code === CLOSED, String(error));
});

Deno.test("an opaque caller reason still cancels WebRTC before starting effects", async () => {
	const reason = new Proxy({}, {
		getPrototypeOf() {
			throw new Error("caller reason refused inspection");
		},
	});
	const unexpected = (): never => {
		throw new Error("the cancelled exchange started an effect");
	};
	const error = await failureOf(bringUp(
		fakeHost(),
		{ candidate: unexpected, onCandidate: unexpected },
		mintExchange(),
		TARGET,
		{ iceServers: unexpected },
		AbortSignal.abort(reason),
		"webrtc accept",
		answering(unexpected),
	));
	assert(Object.is(error, reason));
});

Deno.test("closing an unopened exchange settles its candidate wait without a diagnostic", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	const controller = new AbortController();
	const reports: unknown[] = [];
	const reason = new Error("caller closed the exchange");
	try {
		const outcome = failureOf(bringUp(
			fakeHost((_, error) => reports.push(error)),
			{
				candidate() {},
				onCandidate(_exchange, _target, receive) {
					receive(JSON.stringify({ candidate: "early", sdpMid: "0" }));
					return () => {};
				},
			},
			mintExchange(),
			TARGET,
			{},
			controller.signal,
			"webrtc accept",
			answering(() => Promise.reject(new Error("unexpected session"))),
		));
		await settle();
		controller.abort(reason);
		assertEquals(await outcome, reason);
		await settle();
		assertEquals(reports.length, 0);
	} finally {
		fake.restore();
	}
});

Deno.test("cancelling a WebRTC exchange does not wait for ICE credentials", async () => {
	const unexpected = (): never => {
		throw new Error("a peer opened before its ICE credentials arrived");
	};
	const cancellation = { reason: "credential request cancelled" };
	const refusal = new Error("credential service failed late");
	const failures: unknown[] = [];
	for (const late of [cancellation, refusal]) {
		const gate = Promise.withResolvers<RTCIceServer[]>();
		const stop = new AbortController();
		const options: PeerOptions = {
			iceServers(signal) {
				assert(this === options);
				assert(signal === stop.signal);
				return gate.promise;
			},
		};
		const opening = bringUp(
			fakeHost((_operation, error) => failures.push(error)),
			{ candidate: unexpected, onCandidate: unexpected },
			mintExchange(),
			TARGET,
			options,
			stop.signal,
			"webrtc accept",
			answering(unexpected),
		);
		stop.abort(cancellation);
		assertEquals(await failureOf(opening), cancellation);
		gate.reject(late);
		await settle();
	}
	assertEquals(failures.length, 1);
	assertEquals(failures[0], refusal);
});

Deno.test("cancelling after ICE credentials resolve admits no peer or candidate subscription", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const gate = Promise.withResolvers<RTCIceServer[]>();
		const stop = new AbortController();
		const unexpected = (): never => {
			throw new Error("the cancelled exchange negotiated");
		};
		const opening = bringUp(
			fakeHost(),
			{ candidate: unexpected, onCandidate: unexpected },
			mintExchange(),
			TARGET,
			{ iceServers: () => gate.promise },
			stop.signal,
			"webrtc accept",
			answering(unexpected),
		);
		gate.resolve([]);
		queueMicrotask(() => stop.abort());
		const error = await failureOf(opening);
		assert(error instanceof GlowcapError && error.code === CLOSED, String(error));
		assertEquals(fake.instances().length, 0);
	} finally {
		fake.restore();
	}
});

Deno.test("a synchronous cancel during candidate subscription disposes it before negotiation", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const stop = new AbortController();
		const cancellation = new Error("cancelled from inside onCandidate");
		const unexpected = (): never => {
			throw new Error("the cancelled exchange started an effect");
		};
		let disposals = 0;
		const error = await failureOf(bringUp(
			fakeHost(),
			{
				candidate: unexpected,
				onCandidate() {
					stop.abort(cancellation);
					return () => {
						disposals += 1;
					};
				},
			},
			mintExchange(),
			TARGET,
			{},
			stop.signal,
			"webrtc accept",
			{ offerer: false, negotiate: unexpected, opened: unexpected, establish: unexpected },
		));
		assertEquals(error, cancellation);
		assertEquals(disposals, 1);
		assert(fake.instance().calls.includes("close"));
	} finally {
		fake.restore();
	}
});

Deno.test("a cancel racing channel open admits neither the open notification nor a session", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const stop = new AbortController();
		const cancellation = new Error("cancelled just after channel open");
		const unexpected = (): never => {
			throw new Error("the cancelled exchange proceeded past channel open");
		};
		const outcome = failureOf(bringUp(
			fakeHost(),
			{ candidate: unexpected, onCandidate: () => () => {} },
			mintExchange(),
			TARGET,
			{},
			stop.signal,
			"webrtc accept",
			{ ...answering(unexpected), opened: unexpected },
		));
		await settle();
		fake.instance().emitDataChannel(fakeChannel({ readyState: "open" }));
		queueMicrotask(() => stop.abort(cancellation));
		assertEquals(await outcome, cancellation);
	} finally {
		fake.restore();
	}
});

Deno.test("cancelling an issued handshake waits for its result and joins a late Session close", async () => {
	for (const completes of [false, true]) {
		const fake = installFakePeerConnection(() => Promise.resolve());
		try {
			const started = Promise.withResolvers<void>();
			const handshake = Promise.withResolvers<Session>();
			const closing = Promise.withResolvers<void>();
			const release = Promise.withResolvers<void>();
			const failure = new Error("issued handshake or its rollback failed");
			const { session, closes } = trackedSession(() => {
				closing.resolve();
				return release.promise;
			});
			const stop = new AbortController();
			const cancellation = completes ? "caller cancelled" : new Error("caller cancelled");
			const diagnostics: unknown[] = [];
			let settled = false;
			const opening = failureOf(bringUp(
				fakeHost((_operation, error) => diagnostics.push(error)),
				{ candidate() {}, onCandidate: () => () => {} },
				mintExchange(),
				TARGET,
				{},
				stop.signal,
				"webrtc accept",
				answering(() => {
					started.resolve();
					return handshake.promise;
				}),
			)).then((error) => {
				settled = true;
				return error;
			});
			await settle();
			fake.instance().emitDataChannel(fakeChannel({ readyState: "open" }));
			await started.promise;
			stop.abort(cancellation);
			assert(fake.instance().calls.includes("close"));
			await settle();
			assert(!settled);
			if (completes) {
				handshake.resolve(session);
				await closing.promise;
				await settle();
				assert(!settled);
				release.reject(failure);
				assertEquals(await opening, cancellation);
				assertEquals(closes(), 1);
				assertEquals(diagnostics.length, 1);
				assertEquals(diagnostics[0], failure);
			} else {
				handshake.reject(failure);
				assertEquals(await opening, cancellation);
				assertEquals(secondaryFailures(cancellation)[0], failure);
				assertEquals(closes(), 0);
				assertEquals(diagnostics.length, 0);
			}
		} finally {
			fake.restore();
		}
	}
});

Deno.test("an abort after the handshake closes the opened session", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const closing = Promise.withResolvers<void>();
		const release = Promise.withResolvers<void>();
		const { session, closes } = trackedSession(() => {
			closing.resolve();
			return release.promise;
		});
		const stop = new AbortController();
		const cancellation = new Error("session owner gave up before handoff");
		const send = Promise.withResolvers<void>();
		const lateSend = new Error("signaling send failed late");
		const diagnostics: unknown[] = [];
		const signaling = {
			candidate: () => send.promise,
			onCandidate: () => () => {},
		};
		// A candidate send still in flight holds the bring-up open past the
		// handshake, and the caller gives up meanwhile.
		const opening = bringUp(
			fakeHost((_operation, error) => diagnostics.push(error)),
			signaling,
			mintExchange(),
			TARGET,
			{},
			stop.signal,
			"webrtc accept",
			answering(() => {
				setTimeout(() => stop.abort(cancellation), 0);
				return Promise.resolve(session);
			}),
		);
		let settled = false;
		const failure = failureOf(opening).then((error) => {
			settled = true;
			return error;
		});
		await settle();
		fake.instance().emitLocalCandidate("in-flight");
		fake.instance().emitDataChannel(fakeChannel({ readyState: "open" }));
		await closing.promise;
		await settle();
		assert(!settled);
		release.resolve();
		assertEquals(await failure, cancellation);
		assertEquals(closes(), 1);
		send.reject(lateSend);
		await settle();
		assertEquals(diagnostics.length, 1);
		assertEquals(diagnostics[0], lateSend);
	} finally {
		fake.restore();
	}
});

Deno.test("a late candidate disposer rejection is observed after cancellation settles", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const stop = new AbortController();
		const refusal = new Error("candidate disposer failed");
		const failures: unknown[] = [];
		const release = Promise.withResolvers<void>();
		let calls = 0;
		const opening = bringUp(
			fakeHost((_operation, error) => failures.push(error)),
			{
				candidate() {},
				onCandidate: () => () => {
					calls += 1;
					return release.promise;
				},
			},
			mintExchange(),
			TARGET,
			{},
			stop.signal,
			"webrtc accept",
			{
				offerer: false,
				negotiate: (_peer, step) => step(() => new Promise<void>(() => {}), "description"),
				establish: () => Promise.reject(new Error("the cancelled exchange opened")),
			},
		);
		let settled = false;
		const failure = failureOf(opening).then((error) => {
			settled = true;
			return error;
		});
		stop.abort();
		assert(fake.instance().calls.includes("close"));
		await settle();
		assert(settled);
		const error = await failure;
		assert(error instanceof GlowcapError && error.code === CLOSED, String(error));
		assertEquals(failures.length, 0);
		release.reject(refusal);
		await settle();
		assertEquals(failures.length, 1);
		assertEquals(failures[0], refusal);
		assertEquals(calls, 1);
	} finally {
		fake.restore();
	}
});

Deno.test("a candidate disposer failure waits for the opened session to retire", async () => {
	const fake = installFakePeerConnection(() => Promise.resolve());
	try {
		const closing = Promise.withResolvers<void>();
		const release = Promise.withResolvers<void>();
		const { session, closes } = trackedSession(() => {
			closing.resolve();
			return release.promise;
		});
		const disposerFailure = new Error("disposer failed");
		const closeFailure = new Error("close failed too");
		const signaling = {
			candidate: () => {},
			onCandidate: () => () => {
				throw disposerFailure;
			},
		};
		const opening = bringUp(
			fakeHost(),
			signaling,
			mintExchange(),
			TARGET,
			{},
			undefined,
			"webrtc accept",
			answering(() => Promise.resolve(session)),
		);
		let settled = false;
		const failure = failureOf(opening).then((error) => {
			settled = true;
			return error;
		});
		await settle();
		fake.instance().emitDataChannel(fakeChannel({ readyState: "open" }));
		await closing.promise;
		await settle();
		assert(!settled);
		release.reject(closeFailure);
		assertEquals(await failure, disposerFailure);
		assertEquals(secondaryFailures(disposerFailure)[0], closeFailure);
		assertEquals(closes(), 1);
	} finally {
		fake.restore();
	}
});
