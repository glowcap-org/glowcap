// The embedder pump choreography the Session drives: read transport packets,
// hand them to the core's transport-packet seam, drain the host's action queue,
// and write what `take_packet` drains. CapTP verbs, hosting, and vows stay
// on `Session`; this module owns only handshake, serve, feed-refusal, flush,
// EOF, and `transport_closed` choreography.
//
// Reading and writing are separate tasks: the session's writer
// (`session/writer.ts`) performs every write. The core bounds each session's
// outbound queue and refuses input past its high-water mark, so the reader
// needs no second bound of its own.

import { hostS } from "./internal/ffi/host.ts";
import type { Ptr } from "./internal/ffi/runtime.ts";
import { ab, outPointer, outUsize, readBytes, releaseManagedFrame } from "./internal/seam.ts";
import {
	type AbortDetail,
	abortDomainLabel,
	checkHost,
	GlowcapError,
	hostError,
	type PartnerAbort,
	retainSecondaryFailure,
	secondaryFailures,
} from "./errors.ts";
import { L } from "./internal/layout.ts";
import {
	CLOSED,
	DRIVER_MAX_WAIT_MS,
	INTERNAL,
	INVALID_ARGUMENT,
	LIFECYCLE_TERMINATING,
	OK,
	SESSION,
	SESSION_END_CLEAN,
	SESSION_END_SESSION,
	SESSION_END_TRANSPORT,
	SESSION_END_TRANSPORT_DISCARDED,
	TIMEOUT,
	TRANSPORT_ABANDONED,
	TRANSPORT_ENDED,
	TRANSPORT_READ_FAILED,
	TRANSPORT_WRITE_FAILED,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { throwIfCancelled } from "./internal/cancellation.ts";
import { lifecycleClosed } from "./lifecycle.ts";
import { settled } from "./settled.ts";

const utf8Encoder = new TextEncoder();
const utf8Decoder = new TextDecoder();

/** Live state and callbacks `Session` owns that the pump needs. Session builds
 * one of these from its private fields (getters/setters into `#ptr`,
 * `#closing`, …) so this module never reaches into private class state. */
export interface PumpHandle {
	readonly ptr: Ptr;
	readonly released: boolean;
	/** True once the keyed handshake completed (`glowcap_host_session_is_open`). */
	readonly sessionOpen: boolean;
	/** The Session `#closing` flag alone (not `#released`). */
	closingFlag: boolean;
	/** Teardown has begun: `closingFlag || released`. */
	readonly closing: boolean;
	/** Exact first byte-channel failure retained by the owning Session. */
	readonly wireFailure: { readonly error: unknown } | null;
	/** Start the deadline that ends the session's last work. */
	startCloseDeadline(): void;
	/** Wait for `work`, or reject at the close deadline if one is running. */
	withinCloseDeadline(work: Promise<void>): Promise<void>;
	/** Retain an exact terminal failure discovered by this pump. */
	recordWireFailure(error: unknown): void;
	/** Attach a later failure to the one that ended this session, or make it
	 * that failure when none came first. */
	recordWireConsequence(error: unknown): void;
	/** This side has begun to close the transport, which cancels its read and
	 * fails its writes. */
	readonly transportClosing: boolean;
	/** Whether the writer took a frame it has not finished writing, which the
	 * core counts as sent. */
	frameUnwritten: boolean;
	/** The Host accepted this session's one transport report. */
	transportReported: boolean;
	/** The core delivered CLOSE, and the writer owns the transport close. */
	readonly closeDelivered: boolean;
	/** Wake the writer; returns the pass that takes every frame queued so far. */
	requestFlush(): number;
	/** Wait until that pass has finished. */
	written(covering: number): Promise<void>;
	/** Whether the writer or a pending action drain may still have output for
	 * this session. */
	readonly outputPending: boolean;
	/** Resolves once the session's writer has exited. */
	readonly writerExited: Promise<void>;
	/** Session-owned metadata reused by the writer's one drain at a time. */
	readonly outboundScratch: {
		readonly managedFrame: Uint8Array;
		readonly prefix: Uint8Array;
		readonly prefixLen: Uint8Array;
	};
	read(): Promise<Uint8Array | null>;
	write(data: Uint8Array): Promise<void>;
	drainParkedReleases(): void;
	/** Drain the Host's actions. A failed drain is the Host's, which records and
	 * retries it, and this waits for that no longer than the session lasts. */
	kickActions(): Promise<void>;
	/** Make one drain, and leave the retry of a failed one to the Host. */
	tryActions(): Promise<void>;
	/** Wait for the Host's next retry tick, for no longer than the session
	 * lasts. */
	waitForMemory(): Promise<void>;
	/** Start an action drain without waiting for it. */
	scheduleKick(): void;
	/** Wake any parked close driver after an FFI verb that can advance
	 * close-relevant state returns (`Host.signalCloseActivity`). */
	signalCloseActivity(): void;
	closeTransport(): Promise<void>;
}

/** Drive a freshly opened connection's keyed handshake to an open session.
 * The signed `op:start-session` was encoded by the open; its FLUSH is on the
 * action queue, so the first kick puts it on the wire. The core stops
 * consuming at the frame that opens the session, so a fast partner's
 * application frames coalesced behind start-session stay buffered until the
 * Host-owned resume step. Otherwise a pipelined fetch would answer before
 * the object it names exists. Abandonment on failure stays on Session's
 * establish wrapper. */
async function driveHandshake(h: PumpHandle, onFirstInbound?: () => void): Promise<void> {
	await h.kickActions();
	let waitingForPartner = true;
	while (!h.sessionOpen) {
		let chunk: Uint8Array | null;
		try {
			chunk = await h.read();
		} catch (error) {
			if (h.transportClosing) throw error;
			reportTransportClosed(h, TRANSPORT_READ_FAILED, error);
			throw h.wireFailure === null ? error : h.wireFailure.error;
		}
		if (chunk === null) {
			// The Host knows whether the partner's stream was cut inside the hello.
			if (!h.transportClosing) {
				reportTransportClosed(h, TRANSPORT_ENDED);
				if (h.wireFailure !== null) throw h.wireFailure.error;
			}
			throw new GlowcapError(CLOSED, "connection closed during the OCapN handshake");
		}
		if (waitingForPartner) {
			waitingForPartner = false;
			onFirstInbound?.();
		}
		await feed(h, chunk);
	}
}

/** How long a handshake may take. A number of milliseconds counts from the
 * start, and `null` or zero sets no limit. `afterFirstInboundMs` counts from
 * the partner's first bytes, for a connection that waits an unknown time for
 * its partner to arrive, such as a relay registration. */
export type HandshakeBudget = number | null | { readonly afterFirstInboundMs: number };

/** A handshake budget a timer honors exactly: whole milliseconds from 1 through
 * `DRIVER_MAX_WAIT_MS`, or `null` for no limit, which `null` and `0` both ask
 * for. A timer given more fires at once, and one given less than a millisecond
 * or a negative count means nothing a caller asked for. Every caller-supplied
 * budget passes through here before anything adds to it. */
export function handshakeBudgetMs(ms: number | null): number | null {
	if (ms === null || ms === 0) return null;
	if (!Number.isInteger(ms) || ms < 1 || ms > DRIVER_MAX_WAIT_MS) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			`a handshake timeout is whole milliseconds from 1 through ${DRIVER_MAX_WAIT_MS}, or null or 0 for no limit`,
		);
	}
	return ms;
}

/** Drive the handshake under its caller-selected anti-hang budget. An abort of
 * `signal` closes the session, and the caller joins that close when the
 * handshake fails. */
export async function runHandshake(h: PumpHandle, budget: HandshakeBudget, signal?: AbortSignal): Promise<void> {
	throwIfCancelled(signal);
	const cancel = () => void settled(h.closeTransport());
	signal?.addEventListener("abort", cancel, { once: true });
	try {
		await handshakeWithin(h, budget);
	} finally {
		signal?.removeEventListener("abort", cancel);
	}
}

function handshakeWithin(h: PumpHandle, budget: HandshakeBudget): Promise<void> {
	const parked = typeof budget === "object" && budget !== null;
	const asked = parked ? budget.afterFirstInboundMs : budget;
	const timeoutMs = handshakeBudgetMs(asked);
	if (timeoutMs === null) return driveHandshake(h);
	let timer: ReturnType<typeof setTimeout> | undefined;
	const bound = Promise.withResolvers<never>();
	const arm = () => {
		timer = setTimeout(
			() =>
				bound.reject(
					new GlowcapError(
						TIMEOUT,
						`the partner did not finish the OCapN handshake within ${timeoutMs}ms`,
					),
				),
			timeoutMs,
		);
	};
	if (!parked) arm();
	const handshake = driveHandshake(h, parked ? arm : undefined);
	return Promise.race([handshake, bound.promise]).finally(() => clearTimeout(timer));
}

/** Run the inbound loop: read transport packets, hand them to the Host
 * transport-packet seam (behaviors run and vow completions queue inside the
 * feed), and drain the action queue. Resolves when the connection closes
 * cleanly; rejects on a transport or protocol error. */
export async function serveLoop(h: PumpHandle): Promise<void> {
	try {
		await resumeFeed(h);
		while (true) {
			if (h.released || h.closeDelivered) break;
			// Leave the read loop, then run the shared release choreography
			// below. Returning here would resolve serve() while the Host still
			// indexed a dead session.
			let chunk: Uint8Array | null;
			try {
				chunk = await h.read();
			} catch (err) {
				if (!h.transportClosing) reportTransportClosed(h, TRANSPORT_READ_FAILED, err);
				break;
			}
			if (chunk === null) {
				h.startCloseDeadline();
				await h.withinCloseDeadline(finishOutput(h));
				break; // clean EOF
			}
			if (h.closeDelivered) break;
			await feed(h, chunk);
		}
	} catch (err) {
		if (!h.transportClosing) h.recordWireConsequence(err);
	}

	// The first failure is the one serve() reports, and it retains those that
	// follow. A delivered CLOSE leaves the last frames to the writer, which then
	// closes the transport. After a failure nothing more can be written.
	const joinsClose = h.closeDelivered || !h.released;
	if (h.closeDelivered && h.wireFailure === null) await h.writerExited;
	if (!h.released) {
		h.closingFlag = true;
		reportTransportClosed(h, TRANSPORT_ABANDONED);
		// The physical loss retires close-relevant session state; wake any
		// parked close driver.
		h.signalCloseActivity();
		// The report queued the CLOSE and the broken calls' failures. Drain
		// them before the release, for no longer than the close may take.
		h.startCloseDeadline();
		try {
			await h.withinCloseDeadline(h.kickActions());
		} catch (err) {
			h.recordWireConsequence(err);
		}
		if (h.closeDelivered && h.wireFailure === null) await h.writerExited;
	}
	// A transport closed before any CLOSE left serve() its result already, and
	// the close that closed it waits for the channel.
	try {
		if (joinsClose) await h.closeTransport();
	} catch (err) {
		h.recordWireConsequence(err);
	}

	if (h.wireFailure !== null) throw h.wireFailure.error;
}

/** Write everything the Host queued before the partner ended its stream, then
 * report the transport closed. The partner ended only its own direction and may
 * still be reading. A taken frame can release input or work that queues more,
 * so the rounds end only when no drain is pending and the writer has nothing to do.
 * The report follows that check without suspending, so nothing can be queued
 * between them. */
async function finishOutput(h: PumpHandle): Promise<void> {
	while (true) {
		await h.kickActions();
		if (h.released || h.closeDelivered) return;
		if (!h.outputPending) return reportTransportClosed(h, TRANSPORT_ENDED);
		await h.written(h.requestFlush());
	}
}

/** Tell the core how this session's transport ended, once, and record the
 * failures its answer names. `error` is the transport's own, when it failed.
 * After the report only a write still in flight can fail, and that failure is
 * the session's. A refused report retired nothing, so the next one asks again. */
export function reportTransportClosed(h: PumpHandle, end: number, error?: unknown): void {
	const own = end === TRANSPORT_READ_FAILED || end === TRANSPORT_WRITE_FAILED ? [error] : [];
	for (const failure of h.transportReported ? own : askSessionEnd(h, end, own)) h.recordWireConsequence(failure);
}

/** Make the report, and return the failures the session ended with, the cause
 * first. */
function askSessionEnd(h: PumpHandle, end: number, own: readonly unknown[]): readonly unknown[] {
	const text = utf8Encoder.encode("connection closed");
	const out = new Uint8Array(4);
	const rc = hostS.glowcap_host_session_transport_closed(
		h.ptr,
		ab(text),
		BigInt(text.length),
		end,
		h.frameUnwritten ? 1 : 0,
		ab(out),
	);
	if (rc !== OK) return [...own, hostError(rc)];
	h.transportReported = true;
	const outcome = new DataView(out.buffer).getUint32(0, true);
	switch (outcome) {
		case SESSION_END_CLEAN:
			return [];
		case SESSION_END_TRANSPORT:
			return own;
		case SESSION_END_TRANSPORT_DISCARDED:
			return [...own, ...sessionFailure(h)];
		case SESSION_END_SESSION:
			return [...sessionFailure(h), ...own];
		default:
			return [...own, new GlowcapError(INTERNAL, `glowcap ABI returned unknown session end ${outcome}`)];
	}
}

/** The failure the Host ended this session with, unless a refused feed already
 * recorded it. */
function sessionFailure(h: PumpHandle): readonly unknown[] {
	let abort: AbortDetail | null;
	try {
		abort = lastAbort(h);
	} catch (error) {
		return [error];
	}
	if (abort === null) return [new GlowcapError(INTERNAL, "the Host named no failure for the session it ended")];
	const { errorName } = abort;
	const first = h.wireFailure?.error;
	const recorded = [first, ...secondaryFailures(first)].some((error) =>
		error instanceof GlowcapError && error.abort?.errorName === errorName
	);
	return recorded ? [] : [endedWith(abort)];
}

/** The failure of a session the Host ended for `abort`. */
function endedWith(abort: AbortDetail): GlowcapError {
	const failure = new GlowcapError(SESSION, `the session ended with ${abort.errorName}`);
	failure.abort = abort;
	return failure;
}

/** Feed freshly read transport packets to the core. The Host session decides
 * from transport metadata whether a packet is a byte-stream chunk or one bare
 * frame; the binding never branches on concrete transport names. */
export async function feed(h: PumpHandle, chunk: Uint8Array): Promise<void> {
	while (true) {
		if (h.released) return;
		const inputWasClosed = inputAlreadyClosed(h);
		// Behaviors run synchronously inside this call.
		const rc = hostS.glowcap_host_session_feed_packet(h.ptr, ab(chunk), BigInt(chunk.length));
		// Parked releases drain before the refusal check, matching the Python
		// and Rust pumps, so a mid-feed close's C release never waits behind a
		// refused feed's raise.
		h.drainParkedReleases();
		// The feed dispatched frames and may have advanced close-relevant state
		// even when it queued no action; wake any parked close driver.
		h.signalCloseActivity();
		// Cancellation can seal ingress before its CLOSE action is delivered.
		// That pre-existing close barrier is not a new wire failure.
		if (rc === OK || (rc === CLOSED && inputWasClosed)) break;
		await feedRefused(h, rc);
	}
	// Do not wait for a retry, which could outlast the partner's stream.
	await h.tryActions();
}

/** Act on a refused feed, by the rule `glowcap_host_session_feed_bytes` states.
 * Pressure consumed nothing and never ends a session, so this returns when the
 * same input can be fed again: once there is outbound room, or at the Host's
 * next retry tick for want of memory. Any other refusal is thrown. */
async function feedRefused(h: PumpHandle, rc: number): Promise<void> {
	if (rc === WOULD_BLOCK) return await awaitOutboundRoom(h);
	if (rc === INTERNAL && lastAbort(h) === null) return await h.waitForMemory();
	await raiseFeedRefusal(h, hostError(rc));
}

/** The core refused input until its outbound queue drains below the
 * high-water mark. Drain queued work into frames, then wait for the writer to
 * take them before the caller feeds again. */
async function awaitOutboundRoom(h: PumpHandle): Promise<void> {
	await h.kickActions();
	await h.written(h.requestFlush());
}

/** Resume input the Host retained during a prior feed: frames held behind
 * the handshake open, or input held while the session sat at its outbound
 * high-water mark (a would-block waits for outbound room and retries).
 * Message-framed sessions have no hidden tail. */
async function resumeFeed(h: PumpHandle): Promise<void> {
	while (true) {
		if (h.released) return;
		const inputWasClosed = inputAlreadyClosed(h);
		const rc = hostS.glowcap_host_session_resume_feed(h.ptr);
		h.drainParkedReleases();
		h.signalCloseActivity();
		if (rc === OK) break;
		if (rc === CLOSED) {
			// The held input ended the session only when the last abort says so.
			// Otherwise the session was already ending.
			const abort = inputWasClosed ? null : lastAbort(h);
			if (abort === null) break;
			await raiseFeedRefusal(h, endedWith(abort));
		} else await feedRefused(h, rc);
	}
	// Do not wait for a retry, which could outlast the partner's stream.
	await h.tryActions();
}

/** Observe the core's admission phase before dispatch, only during local
 * close. FINISH still admits input that can fail. The u32 projection is
 * call-scoped storage, named in the memory ledger, with no per-session field. */
function inputAlreadyClosed(h: PumpHandle): boolean {
	return h.closing && sessionEnded(h.ptr);
}

/** Whether the core ended this session, though its CLOSE may still be queued. */
export function sessionEnded(ptr: Ptr): boolean {
	const state = new Uint8Array(4);
	const rc = hostS.glowcap_host_session_lifecycle_state(ptr, ab(state));
	if (rc !== OK && rc !== TIMEOUT) checkHost(rc);
	const lifecycle = new DataView(state.buffer).getUint32(0, true);
	return lifecycleClosed(lifecycle) || lifecycle === LIFECYCLE_TERMINATING;
}

/** Read the partner's retained `op:abort` from a live session handle, or null
 * when none arrived. The first call reads the message length, the second
 * copies exactly that many bytes. */
export function readPartnerAbort(ptr: Ptr): PartnerAbort | null {
	const kindPtr = new Uint8Array(L.ptrSize);
	const kindLen = new Uint8Array(L.ptrSize);
	const messageLen = new Uint8Array(L.ptrSize);
	let rc = hostS.glowcap_host_session_partner_abort(ptr, ab(kindPtr), ab(kindLen), null, 0n, ab(messageLen));
	if (rc === WOULD_BLOCK) return null;
	checkHost(rc);
	const message = new Uint8Array(Number(outUsize(messageLen)));
	rc = hostS.glowcap_host_session_partner_abort(ptr, null, null, ab(message), BigInt(message.length), null);
	checkHost(rc);
	return {
		kind: utf8Decoder.decode(readBytes(outPointer(kindPtr), outUsize(kindLen))),
		message: utf8Decoder.decode(message),
	};
}

/** The typed cause of this CapTP session's most recent local dispatch failure,
 * or null when none has been recorded. The flat per-feed error code names
 * the failure family; this names the member. */
export function lastAbort(h: PumpHandle): AbortDetail | null {
	if (h.released) return null;
	const buf = new Uint8Array(L.LAST_ABORT_SIZE);
	const rc = hostS.glowcap_host_session_last_abort(h.ptr, ab(buf));
	if (rc === WOULD_BLOCK) return null;
	checkHost(rc);
	const dv = new DataView(buf.buffer);
	const text = (off: number, lenOff: number): string =>
		utf8Decoder.decode(
			readBytes(L.getPtr(dv, off), L.getUsize(dv, lenOff)),
		);
	const domainNum = dv.getUint32(L.LAST_ABORT_DOMAIN_OFF, true);
	const deliveryErrorLen = L.getUsize(dv, L.LAST_ABORT_ABORT_DELIVERY_ERROR_NAME_LEN_OFF);
	const secondaryErrorLen = L.getUsize(dv, L.LAST_ABORT_SECONDARY_ERROR_NAME_LEN_OFF);
	return {
		domain: abortDomainLabel(domainNum),
		kind: dv.getUint32(L.LAST_ABORT_HAS_KIND_OFF, true) !== 0
			? text(L.LAST_ABORT_KIND_NAME_OFF, L.LAST_ABORT_KIND_NAME_LEN_OFF)
			: null,
		message: text(L.LAST_ABORT_MESSAGE_OFF, L.LAST_ABORT_MESSAGE_LEN_OFF),
		errorName: text(L.LAST_ABORT_ERROR_NAME_OFF, L.LAST_ABORT_ERROR_NAME_LEN_OFF),
		abortDeliveryErrorName: deliveryErrorLen === 0n
			? null
			: text(L.LAST_ABORT_ABORT_DELIVERY_ERROR_NAME_OFF, L.LAST_ABORT_ABORT_DELIVERY_ERROR_NAME_LEN_OFF),
		secondaryErrorName: secondaryErrorLen === 0n
			? null
			: text(L.LAST_ABORT_SECONDARY_ERROR_NAME_OFF, L.LAST_ABORT_SECONDARY_ERROR_NAME_LEN_OFF),
		secondaryErrorCount: dv.getUint32(L.LAST_ABORT_SECONDARY_ERROR_COUNT_OFF, true),
	};
}

/** Throw `err`, the failure of a refused feed, once its effects are written.
 * Capture last_abort before another verb can clobber it, then run the shared
 * action drain so the projected op:abort (and any CLOSE/FAIL queued with it)
 * leave through the same spine as a steady FLUSH, not a private
 * `take_outbound` path. The serve loop reports the transport closed next, so
 * the abort must be written first. */
export async function raiseFeedRefusal(h: PumpHandle, err: GlowcapError): Promise<never> {
	// Publish before diagnostics or the final drain can retire the Session.
	// Every terminal observer must retain the refusal which caused that work.
	h.recordWireFailure(err);
	try {
		err.abort = lastAbort(h);
	} catch (diagnosticFailure) {
		retainSecondaryFailure(err, diagnosticFailure);
	}
	try {
		await h.kickActions();
		await h.written(h.requestFlush());
	} catch (drainFailure) {
		// The local typed refusal remains primary, but projecting its abort and
		// terminal effects is part of the same failed operation. Retain that
		// secondary cause instead of making the diagnostic disappear.
		retainSecondaryFailure(err, drainFailure);
	}
	throw err;
}

/** Drain every transport-ready packet on this CapTP session and write its
 * prefix/body pair in order. Only the session's writer calls this, so one
 * drain runs at a time. Byte-stream sessions receive an outer-frame prefix.
 * Message-framed sessions receive an empty prefix. */
export async function flushOutbound(h: PumpHandle): Promise<void> {
	const { managedFrame: mf, prefix, prefixLen } = h.outboundScratch;
	while (true) {
		if (h.released) return;
		const rc = hostS.glowcap_host_session_take_packet(
			h.ptr,
			ab(mf),
			ab(prefix),
			BigInt(prefix.length),
			ab(prefixLen),
		);
		if (rc === WOULD_BLOCK) return;
		if (rc !== OK) {
			await takeRefused(h, rc);
			continue;
		}
		h.frameUnwritten = true;
		let frame: Uint8Array;
		try {
			const dv = new DataView(mf.buffer);
			frame = readBytes(
				L.getPtr(dv, L.MANAGED_FRAME_BYTES_OFF),
				L.getUsize(dv, L.MANAGED_FRAME_LEN_OFF),
			);
		} finally {
			releaseManagedFrame(mf);
		}
		// The take may have made room for held input, which the next drain
		// runs. A partner slow to read this frame must not delay it.
		h.scheduleKick();
		const prefixBytes = prefix.subarray(0, Number(outUsize(prefixLen)));
		if (prefixBytes.length > 0) await h.write(prefixBytes);
		await h.write(frame);
		h.frameUnwritten = false;
	}
}

/** Act on a failed take, by the rule `glowcap_host_session_take_outbound`
 * states. A frame refused for want of memory is still queued, so this returns
 * when it can be taken again. When the Host ended the session inside the take,
 * its answer to the transport report names the failure. */
async function takeRefused(h: PumpHandle, rc: number): Promise<void> {
	const refusal = hostError(rc);
	const ended = lastAbort(h) !== null;
	if (rc === INTERNAL && !ended) return await h.waitForMemory();
	if (!ended) h.recordWireConsequence(refusal);
	throw refusal;
}
