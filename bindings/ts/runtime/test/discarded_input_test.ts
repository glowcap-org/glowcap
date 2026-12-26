// What a session still holds when its partner stops reading or ends its stream.
// Input held behind outbound pressure runs as soon as a taken frame makes room.
// At the end of the partner's stream, everything queued is written before the
// session reports closed and the channel closes. Output that cannot be written,
// and received input the Host discards, fail the serve loop.
import { DESIGNATOR_SCHEME_ADDRESS, DRIVER_TRANSPORT_CLOSE_MS, SESSION, TIMEOUT } from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { Host } from "../host.ts";
import { bareLocator } from "../locator.ts";
import { type Channel, currentSession, Session } from "../session.ts";
import { settled } from "../settled.ts";
import { Ref } from "../value.ts";
import { webSocketChannel } from "../websocket.ts";
import { assert } from "../../test/assert.ts";
import { channelPair, within, withVirtualClock } from "../../test/channel_pair.ts";

const TELLS = 5;

/** An open session pair, the accepted side of which has published "service".
 * A call to it tells the caller's object `TELLS` times and then replies. */
interface Rig {
	readonly accepted: Session;
	readonly dialed: Session;
	readonly acceptSide: Channel;
	readonly dialSide: Channel;
	readonly service: Ref;
	/** Every tell the caller's object heard, in order. */
	readonly heard: unknown[];
	readonly acceptedServing: Promise<PromiseSettledResult<void>>;
	readonly dialedServing: Promise<PromiseSettledResult<void>>;
}

async function outcome(serving: Promise<void>): Promise<PromiseSettledResult<void>> {
	const [result] = await Promise.allSettled([serving]);
	return result;
}

async function withRig(
	check: (rig: Rig) => Promise<void>,
	wrapAccepted: (channel: Channel) => Channel = (channel) => channel,
	outboundHighWaterBytes?: number,
): Promise<void> {
	const exporter = new Host();
	const dialer = new Host();
	if (outboundHighWaterBytes != null) exporter.setSessionLimits({ outboundHighWaterBytes });
	exporter.publish("service", (_verb, args) => {
		const [caller] = args;
		assert(caller instanceof Ref, "the call carried no object to tell");
		for (let index = 0; index < TELLS; index++) exporter.tell(caller, "note", [BigInt(index)]);
		return "done";
	});
	try {
		const [dialSide, inner] = channelPair(1 << 16);
		const acceptSide = wrapAccepted(inner);
		const designator = "127.0.0.1:9018";
		const [accepted, dialed] = await Promise.all([
			Session.establishAccepted(exporter, {
				transport: "tcp",
				designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
				serverDesignator: designator,
				channel: acceptSide,
				verifiedChannelKey: null,
			}, 5_000),
			Session.establishDialedLocator(dialer, bareLocator("tcp", designator), dialSide, 5_000, null),
		]);
		const acceptedServing = outcome(accepted.serve());
		const dialedServing = outcome(dialed.serve());
		const service = await dialed.fetch("service");
		assert(service instanceof Ref, "the fetch settled without a capability");
		await check({ accepted, dialed, acceptSide, dialSide, service, heard: [], acceptedServing, dialedServing });
	} finally {
		// best-effort: the test already asserted each session's own outcome.
		await exporter.close().catch(() => {});
		await dialer.close().catch(() => {});
	}
}

/** Hold what the dialed side writes until it includes `marker`, then call
 * `ready` and deliver it all as one chunk. */
function deliverTogether({ dialSide }: Rig, marker: string, ready = () => {}): void {
	const held: number[] = [];
	const write = dialSide.write;
	dialSide.write = (data) => {
		held.push(...data);
		if (!new TextDecoder().decode(Uint8Array.from(held)).includes(marker)) return Promise.resolve();
		dialSide.write = write;
		ready();
		return write(Uint8Array.from(held));
	};
}

/** Deliver what the dialed side writes through `marker` as one chunk, and end
 * the stream right behind it. */
function endBehind(rig: Rig, marker: string, ended = () => {}): void {
	deliverTogether(rig, marker, () => {
		// The accepted side is already parked in a read, which takes the chunk.
		// The read after it is the end of the stream.
		rig.acceptSide.read = () => {
			ended();
			return Promise.resolve(null);
		};
	});
}

/** Hold the first write that includes `marker`, and every later one, until
 * `resume`, as a reader that has stopped does. */
function holdWrites(channel: Channel, marker = ""): { readonly parked: Promise<void>; resume(): void } {
	const parked = Promise.withResolvers<void>();
	const resumed = Promise.withResolvers<void>();
	let stopped = false;
	const write = channel.write;
	channel.write = async (data) => {
		stopped ||= new TextDecoder().decode(data).includes(marker);
		if (stopped) {
			parked.resolve();
			await resumed.promise;
		}
		await write(data);
	};
	return { parked: parked.promise, resume: () => resumed.resolve() };
}

/** Send one call and end the caller's stream right behind its last byte. */
function callThenEnd(rig: Rig, ended?: () => void): Promise<PromiseSettledResult<unknown>> {
	const { dialed, heard, service } = rig;
	endBehind(rig, "last-argument", ended);
	const inbox = dialed.spawn((_verb, args) => {
		heard.push(args[0]);
		return null;
	});
	const reply = dialed.send(service, "call", [inbox, "last-argument"]);
	return Promise.allSettled([reply]).then(([result]) => result);
}

/** Whether `bytes` ends exactly at a frame boundary. */
function endsWhole(bytes: readonly number[]): boolean {
	let offset = 0;
	while (offset < bytes.length) {
		const colon = bytes.indexOf(0x3a, offset);
		if (colon < 0) return false;
		offset = colon + 1 + Number(String.fromCharCode(...bytes.slice(offset, colon)));
	}
	return offset === bytes.length;
}

Deno.test("a partner that ends its stream behind a call reads every frame the call queued", async () => {
	for (let round = 0; round < 20; round++) {
		await withRig(async (rig) => {
			const { acceptSide } = rig;
			const received: number[] = [];
			const write = acceptSide.write;
			// Each write takes a turn of the event loop, as a socket's does.
			acceptSide.write = async (data) => {
				await new Promise((resolve) => setTimeout(resolve, round % 3));
				await write(data);
				received.push(...data);
			};
			const reply = await within(callThenEnd(rig), 2_000, "the call's reply");
			const served = await within(rig.acceptedServing, 2_000, "serve past the partner's end");
			await within(rig.dialedServing, 2_000, "the partner's own read end");
			assert(endsWhole(received), `round ${round}: the partner read a torn frame`);
			assert(
				reply.status === "fulfilled" && reply.value === "done",
				`round ${round}: the reply was lost: ${
					reply.status === "rejected" ? String(reply.reason) : reply.value
				}`,
			);
			assert(
				rig.heard.join() === "0,1,2,3,4",
				`round ${round}: the partner heard tells ${rig.heard.join()}`,
			);
			assert(served.status === "fulfilled", "serve rejected a fully delivered end of stream");
		});
	}
});

Deno.test("input held behind outbound pressure is answered before a clean end closes", async () => {
	// Any queued frame is at this high-water mark, so each answer waits for the
	// one before it to be written.
	await withRig(
		async (rig) => {
			const { acceptSide, accepted, dialed } = rig;
			const write = acceptSide.write;
			acceptSide.write = async (data) => {
				await new Promise((resolve) => setTimeout(resolve, 0));
				await write(data);
			};
			const names = [0, 1, 2, 3, 4, 5].map((index) => `name-${index}`);
			for (const name of names) accepted.host.publish(name, () => null);
			endBehind(rig, "name-5");
			const fetched = Promise.allSettled(names.map((name) => dialed.fetch(name)));
			const answers = await within(fetched, 2_000, "every held fetch");
			const served = await within(rig.acceptedServing, 2_000, "serve past the partner's end");
			const answered = answers.filter((answer) => answer.status === "fulfilled").length;
			assert(answered === names.length, `the partner read ${answered} of ${names.length} answers`);
			assert(served.status === "fulfilled", "serve rejected a fully delivered end of stream");
		},
		undefined,
		1,
	);
});

// The filler's answer alone reaches the mark, so input behind it is held until
// that one frame is taken. The mark leaves room for every other message.
const MARK_BYTES = 512;
const PAST_MARK = "x".repeat(2 * MARK_BYTES);

/** Hold what `sendHeld` sends behind the filler's answer. The partner then
 * reads up to that answer and no further, and `check` runs while the answer's
 * write waits. `sendHeld` must send a message that includes `marker`. */
async function behindUnreadFrame<T>(
	rig: Rig,
	marker: string,
	sendHeld: () => Promise<T>,
	ran: () => boolean,
	check: () => Promise<unknown>,
): Promise<T> {
	const { accepted, acceptSide, dialed } = rig;
	const filled = Promise.withResolvers<void>();
	accepted.host.publish("filler", () => {
		filled.resolve();
		return PAST_MARK;
	});
	const filler = await dialed.fetch("filler");
	const unread = holdWrites(acceptSide, PAST_MARK);
	const earlier = holdWrites(acceptSide);
	let quiet: { resume(): void } | null = null;
	try {
		const fetched = dialed.fetch("service");
		await within(earlier.parked, 1_000, "the write ahead of the filler");
		deliverTogether(rig, marker);
		const sent = Promise.all([fetched, dialed.send(filler, "fill", []), sendHeld()]);
		const held = sent.then(([_fetched, _filled, value]) => value);
		// tolerant: a failed wait below is the test's first error, and the
		// caller reads this outcome otherwise.
		void settled(held);
		await within(filled.promise, 1_000, "the filler");
		// The drain that the filler's chunk started ends within this turn.
		await new Promise((resolve) => setTimeout(resolve, 0));
		assert(!ran(), "the queue at its mark did not hold the input");
		// More input would start a drain of its own and hide a missing one.
		quiet = holdWrites(rig.dialSide);
		earlier.resume();
		await within(unread.parked, 1_000, "the unread write");
		await check();
		quiet.resume();
		unread.resume();
		return await within(held, 2_000, "the held input's outcome");
	} finally {
		earlier.resume();
		quiet?.resume();
		unread.resume();
	}
}

for (const deferred of [false, true]) {
	const reply = deferred ? "deferred" : "immediate";
	Deno.test(`a held call (${reply} reply) runs in its session while the partner is not reading`, async () => {
		await withRig(
			async (rig) => {
				const { accepted, dialed, heard } = rig;
				const ran = Promise.withResolvers<void>();
				const sessions: Array<Session | null> = [];
				accepted.host.publish("held", (_verb, args) => {
					const [caller] = args;
					assert(caller instanceof Ref, "the call carried no object to tell");
					sessions.push(currentSession());
					ran.resolve();
					const made = accepted.host.spawn(() => "made");
					accepted.host.tell(caller, "note", ["heard"]);
					return deferred ? Promise.resolve(made) : made;
				});
				const held = await dialed.fetch("held");
				const inbox = dialed.spawn((_verb, args) => {
					heard.push(args[0]);
					return null;
				});
				const made = await behindUnreadFrame(
					rig,
					"last-argument",
					() => dialed.send(held, "call", [inbox, "last-argument"]),
					() => sessions.length > 0,
					() => within(ran.promise, 1_000, "the held call behind an unread frame"),
				);
				assert(sessions.length === 1 && sessions[0] === accepted, "the held call ran outside its session");
				assert(made instanceof Ref, "the held call replied without the object it made");
				assert(await within(dialed.send(made, "ask", []), 2_000, "the made object") === "made", "wrong object");
				assert(heard.join() === "heard", `the partner heard tells ${heard.join()}`);
			},
			undefined,
			MARK_BYTES,
		);
	});
}

Deno.test("an answer held at the outbound mark settles while the partner is not reading", async () => {
	await withRig(
		async (rig) => {
			const { accepted, dialed } = rig;
			const given = Promise.withResolvers<Ref>();
			accepted.host.publish("give", (_verb, args) => {
				const [object] = args;
				assert(object instanceof Ref, "the call carried no object");
				given.resolve(object);
				return null;
			});
			const asked = Promise.withResolvers<string>();
			await dialed.send(await dialed.fetch("give"), "give", [dialed.spawn(() => asked.promise)]);
			let answered = false;
			const answer = accepted.send(await given.promise, "ask", []).then((value) => {
				answered = true;
				return value;
			});
			const value = await behindUnreadFrame(
				rig,
				"the-answer",
				() => {
					asked.resolve("the-answer");
					return answer;
				},
				() => answered,
				() => within(answer, 1_000, "the held answer behind an unread frame"),
			);
			assert(value === "the-answer", "the held answer changed");
		},
		undefined,
		MARK_BYTES,
	);
});

Deno.test("a write that fails after the partner ended its stream fails serve and close", async () => {
	await withRig(async (rig) => {
		const failure = new Error("the partner reset its read side");
		// The refusal comes back after the serve loop has read the end.
		rig.acceptSide.write = async () => {
			await new Promise((resolve) => setTimeout(resolve, 5));
			throw failure;
		};
		const call = callThenEnd(rig);
		const served = await within(rig.acceptedServing, 2_000, "serve past a failed write");
		assert(served.status === "rejected" && served.reason === failure, "serve hid the failed write");
		const closed = await outcome(within(rig.accepted.close(), 2_000, "close after a failed write"));
		assert(closed.status === "rejected" && closed.reason === failure, "close hid the failed write");
		await within(call, 2_000, "the unanswered call");
	});
});

Deno.test("a partner that ends its stream and never reads is reported at the close deadline", async () => {
	await withRig(async (rig) => {
		const { acceptSide } = rig;
		const parked = Promise.withResolvers<void>();
		const stopped = Promise.withResolvers<void>();
		const closeChannel = acceptSide.close;
		acceptSide.write = async () => {
			parked.resolve();
			await stopped.promise;
			throw new Error("channel closed");
		};
		acceptSide.close = () => {
			stopped.resolve();
			return closeChannel();
		};
		await withVirtualClock(async () => {
			const call = callThenEnd(rig);
			await within(parked.promise, 2_000, "the first unread write");
			const served = await within(rig.acceptedServing, 3_000, "serve past the close deadline");
			assert(
				served.status === "rejected" && served.reason instanceof GlowcapError && served.reason.code === TIMEOUT,
				"serve hid output the partner never read",
			);
			await within(call, 2_000, "the unanswered call");
		});
	});
});

Deno.test("a local close during the final writes stays clean", async () => {
	// The close already gave up what the partner has not read, so a write that
	// then fails is no new failure.
	for (const fails of [false, true]) {
		await withRig(async (rig) => {
			const { accepted, acceptSide } = rig;
			const parked = Promise.withResolvers<void>();
			const resume = Promise.withResolvers<void>();
			const write = acceptSide.write;
			acceptSide.write = async (data) => {
				parked.resolve();
				await resume.promise;
				if (fails) throw new Error("the partner reset its read side");
				await write(data);
			};
			const ended = Promise.withResolvers<void>();
			const call = callThenEnd(rig, () => ended.resolve());
			await within(Promise.all([parked.promise, ended.promise]), 2_000, "the first held write and the end");
			await new Promise((resolve) => setTimeout(resolve, 0));
			const closing = outcome(accepted.close());
			resume.resolve();
			const closed = await within(closing, 2_000, "close during the final writes");
			const served = await within(rig.acceptedServing, 2_000, "serve after a local close");
			assert(closed.status === "fulfilled", "a local close reported a failure");
			assert(served.status === "fulfilled", "serve reported a local close as a failure");
			await within(call, 2_000, "the call a close cut short");
		});
	}
});

Deno.test("a read failure ends the session at once and retains the output it discards", async () => {
	await withRig(async (rig) => {
		const { acceptSide } = rig;
		const failure = new Error("the partner reset the connection");
		const stopped = Promise.withResolvers<void>();
		const closeChannel = acceptSide.close;
		acceptSide.write = () => stopped.promise.then(() => Promise.reject(new Error("channel closed")));
		acceptSide.close = () => {
			stopped.resolve();
			return closeChannel();
		};
		const call = callThenEnd(rig, () => {
			throw failure;
		});
		const served = await within(rig.acceptedServing, 2_000, "serve past a failed read");
		assert(served.status === "rejected" && served.reason === failure, "serve replaced the failed read");
		const [discarded] = secondaryFailures(failure);
		assert(
			discarded instanceof GlowcapError && discarded.code === SESSION,
			`the output the failed read discarded was reported as ${String(discarded)}`,
		);
		await within(call, 2_000, "the unanswered call");
	});
});

Deno.test("an end of stream that discards received input fails serve after teardown", async () => {
	await withVirtualClock(async () => {
		const server = new Host();
		const client = new Host();
		// Any queued reply is at the high-water mark, so the first fetch answered
		// holds the ones behind it.
		server.setSessionLimits({ outboundHighWaterBytes: 1 });
		const fetches: Promise<unknown>[] = [];
		try {
			const [dialSide, acceptSide] = channelPair(1 << 16);
			const designator = "127.0.0.1:9017";
			const [accepted, dialed] = await Promise.all([
				Session.establishAccepted(server, {
					transport: "tcp",
					designatorScheme: DESIGNATOR_SCHEME_ADDRESS,
					serverDesignator: designator,
					channel: acceptSide,
					verifiedChannelKey: null,
				}, 5_000),
				Session.establishDialedLocator(client, bareLocator("tcp", designator), dialSide, 5_000, null),
			]);
			// Collect six fetches, then deliver them in one read and end the stream.
			const held: number[] = [];
			const collected = Promise.withResolvers<void>();
			dialSide.write = (data) => {
				held.push(...data);
				if (new TextDecoder().decode(Uint8Array.from(held)).includes("name-5")) collected.resolve();
				return Promise.resolve();
			};
			for (let index = 0; index < 6; index++) fetches.push(dialed.fetch(`name-${index}`).catch(() => {}));
			await within(collected.promise, 1_000, "six fetches written");
			const chunks: Array<Uint8Array | null> = [Uint8Array.from(held), null];
			acceptSide.read = () => Promise.resolve(chunks.shift() ?? null);
			const stopped = Promise.withResolvers<void>();
			acceptSide.write = () => stopped.promise.then(() => Promise.reject(new Error("channel closed")));
			let closes = 0;
			const closeChannel = acceptSide.close;
			acceptSide.close = () => {
				closes++;
				stopped.resolve();
				return closeChannel();
			};
			// The drain that follows the report settles what the retirement broke.
			let drained = false;
			const started = performance.now();
			const settleActions = server.settleActions;
			server.settleActions = async () => {
				await settleActions.call(server);
				if (closes === 0 && performance.now() - started >= DRIVER_TRANSPORT_CLOSE_MS) drained = true;
			};

			const [served] = await Promise.allSettled([within(accepted.serve(), 3_000, "serve past its stream")]);
			assert(
				served.status === "rejected" && served.reason instanceof GlowcapError && served.reason.code === TIMEOUT,
				"serve hid replies the partner never read",
			);
			// The unread replies held the input behind them, so its loss is retained
			// on the failure that caused it.
			const [discarded] = secondaryFailures(served.reason);
			assert(
				discarded instanceof GlowcapError && discarded.code === SESSION &&
					discarded.message.includes("ReceivedInputDiscarded"),
				`the discarded input was reported as ${String(discarded)}`,
			);
			assert(drained, "the failed report skipped the action drain");
			assert(closes === 1, `the failed report left ${closes} channel closes`);
		} finally {
			await server.close().catch(() => {});
			await client.close().catch(() => {});
			await Promise.all(fetches);
		}
	});
});

Deno.test("a WebSocket that closes cleanly over queued output fails serve", async () => {
	// A Close frame ends both directions, so what the Host still holds can only
	// be reported. This socket relays the session's bytes until it closes.
	let end = () => {};
	await withRig(
		async (rig) => {
			const call = callThenEnd(rig, () => end());
			const served = await within(rig.acceptedServing, 2_000, "serve past a closed WebSocket");
			assert(
				served.status === "rejected" && String(served.reason).includes("WebSocket closed"),
				"serve reported a clean end over output the socket never took",
			);
			await within(call, 2_000, "the unanswered call");
		},
		(inner) => {
			const socket = new RelayedSocket(inner);
			end = () => socket.end();
			const webSocket: unknown = socket;
			assert(isWebSocket(webSocket), "the relayed socket lacks the WebSocket surface");
			return webSocketChannel(webSocket);
		},
	);
});

function isWebSocket(value: unknown): value is WebSocket {
	return value instanceof RelayedSocket;
}

/** The WebSocket surface the channel uses, carried over an in-memory channel. */
class RelayedSocket {
	binaryType: BinaryType = "blob";
	readyState: number = WebSocket.OPEN;
	bufferedAmount = 0;
	onmessage: ((event: MessageEvent) => void) | null = null;
	onclose: ((event: CloseEvent) => void) | null = null;
	onerror: (() => void) | null = null;
	readonly #inner: Channel;

	constructor(inner: Channel) {
		this.#inner = inner;
		void this.#relay();
	}

	async #relay(): Promise<void> {
		while (true) {
			const chunk = await this.#inner.read();
			if (chunk == null) return;
			this.onmessage?.(new MessageEvent("message", { data: chunk.slice().buffer }));
		}
	}

	addEventListener(): void {}
	removeEventListener(): void {}

	send(data: Uint8Array): void {
		void this.#inner.write(data);
	}

	/** The partner's normal Close, with this side's echo already sent. */
	end(): void {
		if (this.readyState === WebSocket.CLOSED) return;
		this.readyState = WebSocket.CLOSED;
		void this.#inner.close();
		this.onclose?.(new CloseEvent("close", { wasClean: true, code: 1000 }));
	}

	close(): void {
		this.end();
	}
}
