// What a session still holds when its partner stops reading or ends its stream.
// Input held behind outbound pressure runs as soon as a taken frame makes room.
// At the end of the partner's stream, everything queued is written before the
// session reports closed and the channel closes. Output that cannot be written,
// and received input the Host discards, fail the serve loop.
import { CLOSED, SESSION, TIMEOUT } from "@glowcap/abi";
import { GlowcapError, secondaryFailures } from "../errors.ts";
import { type Channel, currentSession, Session } from "../session.ts";
import { settled } from "../settled.ts";
import { Ref } from "../value.ts";
import { webSocketChannel } from "../websocket.ts";
import { assert } from "../../test/assert.ts";
import { within, withVirtualClock } from "../../test/channel_pair.ts";
import {
	BusyHost,
	callThenEnd,
	deliverTogether,
	endBehind,
	holdWrites,
	outcome,
	type Rig,
	withRig,
} from "../../test/ending_rig.ts";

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

Deno.test("a partner that reads again after its stream ended gets every reply", async () => {
	// At the one-byte mark each reply also waits for the one before it.
	for (const outboundHighWaterBytes of [undefined, 1]) {
		await withRig(
			async (rig) => {
				const { accepted, acceptSide, dialed } = rig;
				const names = Array.from({ length: 6 }, (_, index) => `name-${index}`);
				for (const name of names) accepted.host.publish(name, () => name);
				const ended = Promise.withResolvers<void>();
				const unread = holdWrites(acceptSide);
				endBehind(rig, "name-5", () => ended.resolve());
				const fetched = Promise.allSettled(names.map((name) => dialed.fetch(name)));
				await within(Promise.all([unread.parked, ended.promise]), 2_000, "the unread write and the end");
				// The serve loop reaches its last round while the write waits.
				await new Promise((resolve) => setTimeout(resolve, 5));
				unread.resume();
				const answers = await within(fetched, 2_000, "every reply");
				const served = await within(rig.acceptedServing, 2_000, "serve past the partner's end");
				const answered = answers.filter((answer) => answer.status === "fulfilled").length;
				assert(answered === names.length, `the partner read ${answered} of ${names.length} replies`);
				assert(served.status === "fulfilled", "serve rejected a fully delivered end of stream");
			},
			undefined,
			outboundHighWaterBytes,
		);
	}
});

Deno.test("a finishing close settles when its session fails first", async () => {
	// The close waits for the fetches held behind the parked first reply.
	for (const how of ["the write failed", "the deadline passed", "the read failed"]) {
		await withRig(
			async (rig) => {
				const { accepted, acceptSide, dialed } = rig;
				const lost = new Error(how);
				const parked = Promise.withResolvers<void>();
				const fail = Promise.withResolvers<never>();
				void settled(fail.promise);
				acceptSide.write = () => {
					parked.resolve();
					return fail.promise;
				};
				const closeChannel = acceptSide.close;
				const inbound = Promise.withResolvers<void>();
				acceptSide.close = () => {
					fail.reject(lost);
					inbound.resolve();
					return closeChannel();
				};
				endBehind(rig, "name-2", () => inbound.promise);
				const fetches = Array.from({ length: 3 }, (_, index) => dialed.fetch(`name-${index}`));
				const fetched = Promise.allSettled(fetches);
				await within(parked.promise, 2_000, "the first reply's write");
				let finished = false;
				const closing = outcome(accepted.close({ pending: "finish", graceMs: null })).finally(() =>
					finished = true
				);
				await new Promise((resolve) => setTimeout(resolve, 5));
				assert(!finished, `${how}: the close did not wait for its held input`);
				await withVirtualClock(async () => {
					if (how === "the write failed") fail.reject(lost);
					else if (how === "the read failed") inbound.reject(lost);
					else inbound.resolve();
					const closed = await within(closing, 60_000, `the finishing close: ${how}`);
					const served = await within(rig.acceptedServing, 60_000, `serve: ${how}`);
					for (const [verb, result] of [["close", closed], ["serve", served]] as const) {
						assert(result.status === "rejected", `${verb} hid that ${how}`);
						const reason: unknown = result.reason;
						const timedOut = reason instanceof GlowcapError && reason.code === TIMEOUT;
						assert(
							how === "the deadline passed" ? timedOut : reason === lost,
							`${verb}, ${how}: ${reason}`,
						);
						// The failed read also cost the replies the close had promised.
						if (how !== "the read failed") continue;
						const verdicts = secondaryFailures(lost).map(String);
						assert(
							verdicts.length === 1 && verdicts[0].includes("QueuedOutputDiscarded"),
							`${verb} reported ${verdicts} beside the failed read`,
						);
					}
				});
				await dialed.close();
				await within(fetched, 2_000, "the unanswered fetches");
			},
			undefined,
			1,
		);
	}
});

Deno.test("a read that fails under a finishing close with nothing to write is clean", async () => {
	await withRig(async (rig) => {
		const { accepted, dialed } = rig;
		dialed.host.publish("ask", () => new Promise<null>(() => {}));
		accepted.host.publish("last", () => "last");
		const ask = await accepted.fetch("ask");
		const asking = outcome(Promise.resolve(accepted.send(ask, "ask", [])).then(() => {}));
		const inbound = Promise.withResolvers<void>();
		endBehind(rig, "last", () => inbound.promise);
		await within(dialed.fetch("last"), 2_000, "the last reply");
		let finished = false;
		const closing = outcome(accepted.close({ pending: "finish", graceMs: null })).finally(() => finished = true);
		await new Promise((resolve) => setTimeout(resolve, 5));
		assert(!finished, "the close did not wait for the unanswered call");
		inbound.reject(new Error("the read failed"));
		const closed = await within(closing, 2_000, "the finishing close");
		assert(closed.status === "fulfilled", "the close reported a read that lost no output");
		const served = await within(rig.acceptedServing, 2_000, "serve");
		assert(served.status === "fulfilled", "serve reported a read that lost no output");
		const asked = await within(asking, 2_000, "the unanswered call");
		assert(asked.status === "rejected", "the call outlived its session");
	});
});

/** End the stream, tell the partner `microtasks` or one more event loop turn
 * later, and report whether the ending session accepted the tell. */
async function tellAfterEnd(microtasks: number, nextTurn: boolean): Promise<boolean> {
	let sent = false;
	await withRig(async (rig) => {
		const { accepted, dialed } = rig;
		dialed.host.publish("inbox", (_verb, args) => {
			rig.heard.push(args[0]);
			return null;
		});
		accepted.host.publish("last", () => "last");
		const inbox = await accepted.fetch("inbox");
		assert(inbox instanceof Ref, "the fetch settled without a capability");
		const ended = Promise.withResolvers<void>();
		endBehind(rig, "last", () => ended.resolve());
		const last = dialed.fetch("last");
		await ended.promise;
		if (nextTurn) await new Promise((resolve) => setTimeout(resolve, 0));
		for (let index = 0; index < microtasks; index++) await null;
		try {
			accepted.host.tell(inbox, "note", ["late"]);
			sent = true;
		} catch (error) {
			assert(error instanceof GlowcapError && error.code === CLOSED, `the tell was refused: ${error}`);
		}
		const at = `${microtasks} microtasks${nextTurn ? " into the next turn" : ""} after the end`;
		const served = await within(rig.acceptedServing, 2_000, "serve past the partner's end");
		assert(served.status === "fulfilled", `${at}: ${served.status === "rejected" ? served.reason : ""}`);
		await within(last, 2_000, "the last reply");
		await within(rig.dialedServing, 2_000, "the partner's own read end");
		assert(rig.heard.length === (sent ? 1 : 0), `${at}: the partner heard ${rig.heard.length} tells`);
	});
	return sent;
}

Deno.test("a tell the ending session accepts is written", async () => {
	// Tell at each turn from the end of the stream to the close, so the last
	// one falls just before the transport is reported closed.
	for (const nextTurn of [false, true]) {
		let microtasks = 0;
		while (await tellAfterEnd(microtasks, nextTurn)) microtasks++;
		assert(nextTurn || microtasks > 1, "no tell followed the end of the stream");
	}
});

Deno.test("a steady supply of other drains does not delay a clean end", async () => {
	const host = new BusyHost();
	await withRig(
		async (rig) => {
			const call = callThenEnd(rig);
			// Each drain outlives the start of the next, so one is always running.
			host.hold = () => new Promise((resolve) => setTimeout(resolve, 10));
			const supply = setInterval(() => host.scheduleKick(), 2);
			try {
				const served = await within(rig.acceptedServing, 2_000, "serve beside a busy Host");
				assert(served.status === "fulfilled", "other drains failed a clean end of stream");
				const reply = await within(call, 2_000, "the call's reply");
				assert(reply.status === "fulfilled" && rig.heard.length === 5, "the partner lost output");
			} finally {
				clearInterval(supply);
				host.hold = null;
			}
		},
		undefined,
		undefined,
		host,
	);
});

Deno.test("the failure that ends a session carries the work it discarded", async () => {
	// At the one-byte mark the first reply holds the fetches behind it as input.
	// Without a mark every fetch is answered and its reply queued.
	const marks = [[1, "ReceivedInputDiscarded"], [undefined, "QueuedOutputDiscarded"]] as const;
	for (const [mark, cause] of marks) {
		for (const how of ["the deadline passed", "the read failed", "the write failed"]) {
			await withRig(
				async (rig) => {
					const { accepted, acceptSide, dialed } = rig;
					const at = `${cause}, ${how}`;
					// The one-byte mark refuses the session's own calls.
					let asked: Promise<PromiseSettledResult<void>> | null = null;
					if (mark == null) {
						dialed.host.publish("silent", () => new Promise<null>(() => {}));
						const silent = await accepted.fetch("silent");
						assert(silent instanceof Ref, "the fetch settled without a capability");
						asked = outcome(accepted.send(silent, "ask", []).then(() => {}));
						await new Promise((resolve) => setTimeout(resolve, 5));
					}

					const lost = new Error(how);
					const stopped = Promise.withResolvers<void>();
					let closes = 0;
					const closeChannel = acceptSide.close;
					acceptSide.close = () => {
						closes++;
						stopped.resolve();
						return closeChannel();
					};
					acceptSide.write = async () => {
						if (how === "the write failed") await new Promise((resolve) => setTimeout(resolve, 5));
						else await stopped.promise;
						throw lost;
					};
					endBehind(rig, "name-5", () => {
						if (how === "the read failed") throw lost;
					});
					const fetches = Array.from({ length: 6 }, (_, index) => dialed.fetch(`name-${index}`));
					const fetched = Promise.allSettled(fetches);
					await withVirtualClock(async () => {
						const served = await within(rig.acceptedServing, 60_000, `serve: ${at}`);
						assert(served.status === "rejected", `${at}: serve reported a clean end`);
						const failure: unknown = served.reason;
						if (how === "the deadline passed") {
							assert(failure instanceof GlowcapError && failure.code === TIMEOUT, `${at}: ${failure}`);
						} else assert(failure === lost, `${at}: serve replaced the failure with ${failure}`);
						const verdicts = secondaryFailures(failure).filter((later) =>
							later instanceof GlowcapError && later.code === SESSION
						);
						assert(
							verdicts.length === 1 && String(verdicts[0]).includes(cause),
							`${at}: discarded ${secondaryFailures(failure)}`,
						);
						const closed = await outcome(within(accepted.close(), 60_000, `close: ${at}`));
						assert(
							closed.status === "rejected" && closed.reason === failure,
							`${at}: close hid the failure`,
						);
						if (asked !== null) {
							const answer = await within(asked, 60_000, `the unanswered call: ${at}`);
							assert(answer.status === "rejected", `${at}: the unanswered call settled`);
						}
					});
					assert(closes === 1, `${at}: ${closes} channel closes`);
					await dialed.close();
					await within(fetched, 2_000, "the unanswered fetches");
				},
				undefined,
				mark,
			);
		}
	}
});

Deno.test("a drain that keeps going holds an ended session only to its close deadline", async () => {
	await withRig(async (rig) => {
		const { host } = rig.accepted;
		let running = true;
		let turns = 0;
		const looping: Ref = host.spawn(() => {
			turns++;
			if (running) host.tell(looping, "again", []);
			return null;
		});
		const call = callThenEnd(rig, () => host.tell(looping, "again", []));
		try {
			await withVirtualClock(async () => {
				const served = await within(rig.acceptedServing, 60_000, "serve beside an endless drain");
				assert(
					served.status === "rejected" && served.reason instanceof GlowcapError &&
						served.reason.code === TIMEOUT,
					"serve hid the deadline that ended it",
				);
			});
			// The close ran some of these turns itself, and none lost its tell.
			const before = turns;
			await new Promise((resolve) => setTimeout(resolve, 20));
			assert(turns > before, "closing the session stopped another object's tells");
		} finally {
			running = false;
		}
		await within(call, 2_000, "the call");
	});
});

Deno.test("a local close during the final writes reports only a write that fails", async () => {
	// The close gives up on answers, not on frames already being written, so a
	// write that fails under it is still reported.
	const failure = new Error("the partner reset its read side");
	for (const fails of [false, true]) {
		await withRig(async (rig) => {
			const { accepted, acceptSide } = rig;
			const parked = Promise.withResolvers<void>();
			const resume = Promise.withResolvers<void>();
			const write = acceptSide.write;
			acceptSide.write = async (data) => {
				parked.resolve();
				await resume.promise;
				if (fails) throw failure;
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
			for (const [verb, result] of [["close", closed], ["serve", served]] as const) {
				assert((result.status === "rejected") === fails, `${verb} with a failed write: ${fails}`);
				assert(result.status === "fulfilled" || result.reason === failure, `${verb} replaced the failed write`);
			}
			await within(call, 2_000, "the call a close cut short");
		});
	}
});

Deno.test("a WebSocket that closes cleanly over queued output fails serve", async () => {
	// A Close frame ends both directions, so what the Host still holds can only
	// be reported. This socket relays the session's bytes until it closes.
	await withRig(
		async (rig) => {
			const call = callThenEnd(rig);
			const served = await within(rig.acceptedServing, 2_000, "serve past a closed WebSocket");
			assert(
				served.status === "rejected" && String(served.reason).includes("WebSocket closed"),
				"serve reported a clean end over output the socket never took",
			);
			await within(call, 2_000, "the unanswered call");
		},
		(inner) => {
			const webSocket: unknown = new RelayedSocket(inner);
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
			if (chunk == null) return this.end();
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

Deno.test("bytes behind the partner's abort are no failure while the close waits for a drain", async () => {
	const exporter = new BusyHost();
	await withRig(
		async ({ accepted, acceptSide, acceptedServing, dialed }) => {
			const { read } = acceptSide;
			let behind = 0;
			acceptSide.read = async () => {
				const chunk = await read();
				if (chunk === null || !new TextDecoder().decode(chunk).includes("op:abort")) return chunk;
				exporter.failingPops = 1;
				acceptSide.read = () => {
					acceptSide.read = read;
					behind++;
					return Promise.resolve(new TextEncoder().encode("3:abc"));
				};
				return chunk;
			};
			// The parked read is the channel's own, and this call replaces it.
			await dialed.fetch("service");
			await dialed.close();
			const served = await within(acceptedServing, 2_000, "serve past the partner's abort");
			assert(behind === 1, `the bytes behind the abort were read ${behind} times`);
			assert(served.status === "fulfilled", `serve failed: ${served.status === "rejected" && served.reason}`);
			assert(accepted.partnerAbort() !== null, "the partner's abort was lost");
		},
		undefined,
		undefined,
		exporter,
	);
});
