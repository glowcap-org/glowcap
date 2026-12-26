// One state owner for the public Session. The pump, writer, vow waits, and
// hosting operations borrow this object directly; no per-operation adapters.

import {
	CLOSED,
	HANDSHAKE_TIMEOUT_MS,
	HOST_OUTBOUND_PREFIX_CAP,
	HOST_TRANSPORT_CLOSE_MS,
	OK,
	releaseResultCode,
	TIMEOUT,
	TRANSPORT_ABANDONED,
	TRANSPORT_WRITE_FAILED,
} from "@glowcap/abi";
import {
	type AbortDetail,
	checkHost,
	GlowcapError,
	hostError,
	type PartnerAbort,
	retainSecondaryFailure,
} from "../errors.ts";
import type { Host } from "../host.ts";
import { recordProcessBindingFailure } from "../context.ts";
import { hostS } from "../internal/ffi/host.ts";
import { NULL, type Ptr } from "../internal/ffi/runtime.ts";
import { ab } from "../internal/seam.ts";
import { L } from "../internal/layout.ts";
import {
	closeFailure,
	type CloseOptions,
	encodeCloseOptions,
	finishGraceSpent,
	lifecycleClosed,
	monotonicNowMs,
} from "../lifecycle.ts";
import { type MintAwaitHandle, type PromiseFactoryHandle } from "../promise.ts";
import {
	flushOutbound as pumpFlushOutbound,
	type HandshakeBudget,
	lastAbort as pumpLastAbort,
	type PumpHandle,
	readPartnerAbort,
	reportTransportClosed,
	runHandshake,
	serveLoop,
	sessionEnded,
} from "../pump.ts";
import type { Channel, LoopChannel } from "./channel.ts";
import { traceDrainHost } from "../trace.ts";
import { type BehaviorEntry, type HostingHandle, insideTurn } from "../trampoline.ts";
import { settled } from "../settled.ts";
import { adoptOwnedRef } from "../value.ts";
import type { Argument, Ref, SessionProfile } from "../value.ts";
import { readSessionProfile, readSessionTransportName } from "./metadata.ts";
import { Outbound, type WriterOwner } from "./writer.ts";

function isLoopChannel(transport: Channel): transport is LoopChannel {
	return "driverLoop" in transport && transport.driverLoop != null;
}

// One object per Session replaces the pump and writer-owner objects. Consumers
// call prototype methods on this owner, so vow/hosting operations allocate no
// handle object or adapter closures. A pending vow retains this state until it
// settles; the Host registry keeps the public Session identity for callbacks.
export class SessionState implements PumpHandle, WriterOwner, MintAwaitHandle, PromiseFactoryHandle, HostingHandle {
	readonly #session: object;
	#ptr: Ptr;
	readonly #host: Host;
	readonly #transport: Channel;
	#serving: Promise<void> | null = null;
	// Set the moment teardown begins: an application close, or the transport
	// reporting EOF.
	#closing = false;
	#released = false;
	#partnerAbort: PartnerAbort | null = null;
	#partnerAbortLost = false;
	#releasePending = false;
	#transportClose: Promise<void> | null = null;
	#closePromise: Promise<void> | null = null;
	#closeResolve: (() => void) | null = null;
	#closeReject: ((error: unknown) => void) | null = null;
	// The action drain catches FLUSH/CLOSE write failures so one session's
	// terminal wire fault does not fail an unrelated Host drain. Retain the
	// exact first value here for both observable Session boundaries.
	#wireFailure: { readonly error: unknown } | null = null;
	// The `performance.now()` instant by which this session's close ends. The
	// wait for the partner and the wait for the channel's own close share it.
	#closeDeadline: number | null = null;
	// Armed by `startCloseDeadline`, and cleared when the close settles.
	#closeTimer: ReturnType<typeof setTimeout> | null = null;
	// Rejects when that timer fires, and resolves at the release.
	readonly #ended = Promise.withResolvers<void>();
	// Fired synchronously at the transport-retirement boundary. Applications
	// that own connection-indexed state use this instead of discovering a dead
	// session through a later failed send.
	readonly #closeListeners = new Set<() => void>();
	// The writer task that owns every write to the transport.
	readonly #outbound: Outbound;
	readonly #outboundScratch = {
		managedFrame: new Uint8Array(L.MANAGED_FRAME_SIZE),
		prefix: new Uint8Array(HOST_OUTBOUND_PREFIX_CAP),
		prefixLen: new Uint8Array(8),
	};
	frameUnwritten = false;
	transportReported = false;
	// Distributed GC (ADR-0025), opt-in and off by default (see `gc.ts`).
	gcEnabled = false;

	constructor(ptr: Ptr, host: Host, transport: Channel, session: object) {
		this.#ptr = ptr;
		this.#host = host;
		this.#transport = transport;
		this.#session = session;
		this.#outbound = new Outbound(this);
		// tolerant: the timer records this failure whether or not work waits.
		void settled(this.#ended.promise);
	}

	get ptr(): Ptr {
		return this.#ptr;
	}
	get hostOwner(): Host {
		return this.#host;
	}
	get hostRaw(): Ptr {
		return this.#host.raw;
	}
	get hosted(): Map<bigint, bigint> {
		return this.#host.hosted;
	}
	get released(): boolean {
		return this.#released;
	}
	get closingFlag(): boolean {
		return this.#closing;
	}
	set closingFlag(value: boolean) {
		this.#closing = value;
	}
	get wireFailure(): { readonly error: unknown } | null {
		return this.#wireFailure;
	}
	get closeDelivered(): boolean {
		return this.#outbound.closeDelivered;
	}
	get writerExited(): Promise<void> {
		return this.#outbound.exited;
	}
	get outboundScratch(): PumpHandle["outboundScratch"] {
		return this.#outboundScratch;
	}
	get outputPending(): boolean {
		return this.#outbound.writing || this.#host.drainPending;
	}
	written(covering: number): Promise<void> {
		return this.#outbound.written(covering);
	}
	read(): Promise<Uint8Array | null> {
		return this.#transport.read();
	}
	write(data: Uint8Array): Promise<void> {
		return this.#transport.write(data);
	}
	drainParkedReleases(): void {
		this.#host.drainParkedReleases();
	}
	async kickActions(): Promise<void> {
		await this.tryActions();
		const retry = this.#host.drainRetry;
		if (retry !== null) await this.withinCloseDeadline(retry);
	}
	tryActions(): Promise<void> {
		return this.#host.tryActions();
	}
	waitForMemory(): Promise<void> {
		return this.withinCloseDeadline(this.#host.retryTick());
	}
	signalCloseActivity(): void {
		this.#host.signalCloseActivity();
	}
	drainGc(): void {
		this.#host.drainGc();
	}
	attend(): void {
		this.#attendInbound();
	}
	awaitVow(vow: bigint): Promise<Argument> {
		return this.#host.awaitVow(vow);
	}
	parkVowRelease(vow: bigint): void {
		this.#host.parkVowRelease(vow);
	}
	vowMinted(vow: bigint, trackGc: boolean | "owned" = false): void {
		this.#host.vowMinted(vow, trackGc === "owned" || (trackGc && this.gcEnabled));
	}
	trackVow(handle: object, vow: bigint): void {
		this.#host.trackVow(handle, vow);
	}
	scheduleProgress(): void {
		this.#host.scheduleKick();
	}
	registerBehavior(entry: BehaviorEntry, ffiOwned = false): bigint {
		return this.#host.registerHostedBehavior(entry, ffiOwned);
	}
	[adoptOwnedRef](id: bigint): Ref {
		return this.#host[adoptOwnedRef](id);
	}
	unregisterBehavior(id: bigint): void {
		this.#host.unregisterHostedBehavior(id);
	}
	scheduleKick(): void {
		this.#host.scheduleKick();
	}
	trackWriter(writer: Promise<void>): void {
		this.#host.trackSessionWriter(writer);
	}

	get closing(): boolean {
		return this.#closing || this.#released;
	}

	get transportClosing(): boolean {
		return this.#transportClose !== null;
	}

	get sessionOpen(): boolean {
		return !this.#released &&
			hostS.glowcap_host_session_is_open(this.#ptr) === 1;
	}

	get profile(): SessionProfile {
		this.guardOpen();
		return readSessionProfile(this.#ptr);
	}

	get transportName(): string {
		this.guardOpen();
		return readSessionTransportName(this.#ptr);
	}

	// The construction boundary in Session retires the connection on failure.
	establish(budget: HandshakeBudget = HANDSHAKE_TIMEOUT_MS, signal?: AbortSignal): Promise<void> {
		return runHandshake(this, budget, signal);
	}

	// ── The pump (choreography in pump.ts) ──────────────────────────────────────

	#attendInbound(): Promise<void> {
		if (this.#serving !== null) return this.#serving;
		const transport = this.#transport;
		if (isLoopChannel(transport)) {
			// Post-open setup is done: tell the loop to start delivering
			// this session's inbound, the same contract the byte-fed arm
			// states by resuming retained input before reading.
			transport.driverLoop.serveSession(this.#ptr);
			return this.#serving = transport.waitClosed();
		}
		return this.#serving = serveLoop(this);
	}

	serve(): Promise<void> {
		try {
			return this.#attendInbound();
		} catch (error) {
			return Promise.reject(error);
		}
	}

	onClose(listener: () => void): () => void {
		if (this.#released || this.#transportClose !== null) {
			listener();
			return () => {};
		}
		this.#closeListeners.add(listener);
		return () => this.#closeListeners.delete(listener);
	}

	#notifyCloseListeners(): void {
		for (const listener of this.#closeListeners) {
			this.#closeListeners.delete(listener);
			try {
				listener();
			} catch (error) {
				this.#host.recordCallerlessFailure("session.on-close", error);
			}
		}
	}

	lastAbort(): AbortDetail | null {
		return pumpLastAbort(this);
	}

	partnerAbort(): PartnerAbort | null {
		return this.#released ? this.#partnerAbort : readPartnerAbort(this.#ptr);
	}

	requestFlush(): number {
		return this.#outbound.request();
	}

	/** The milliseconds left before the close deadline, which the first call
	 * sets. */
	#closeTimeLeft(): number {
		const now = performance.now();
		this.#closeDeadline ??= now + HOST_TRANSPORT_CLOSE_MS;
		return Math.max(0, this.#closeDeadline - now);
	}

	/** Bound the session's last work, which every close that joins it waits for.
	 * The channel's `close` stops a write the partner does not read. A
	 * loop-backed session's driver keeps the same deadline. */
	startCloseDeadline(): void {
		if (this.#closeTimer !== null || this.#transportClose !== null || isLoopChannel(this.#transport)) return;
		this.#closeTimer = setTimeout(() => {
			const late = this.closeDelivered
				? "the partner did not read the session's close"
				: "the session did not write what it queued";
			const failure = new GlowcapError(TIMEOUT, `${late} before its deadline`);
			this.#host.recordRetirementFailure(failure);
			this.#ended.reject(failure);
			void settled(this.closeTransport(TRANSPORT_WRITE_FAILED, failure));
			// No writer settles an explicit close whose CLOSE was never delivered.
			if (!this.closeDelivered) this.finishClose(TIMEOUT, failure);
		}, this.#closeTimeLeft());
	}

	/** A failed drain can hold an ended session's CLOSE in the Host's queue. */
	boundRetainedClose(): void {
		if (!this.#released && sessionEnded(this.#ptr)) this.startCloseDeadline();
	}

	/** Wait for `work` until the release, or reject at the close deadline. */
	withinCloseDeadline(work: Promise<void>): Promise<void> {
		return Promise.race([work, this.#ended.promise]);
	}

	closeAfterFlush(result: number): void {
		this.startCloseDeadline();
		this.#outbound.closeAfterFlush(result);
	}

	async flushOutbound(): Promise<void> {
		const transport = this.#transport;
		try {
			if (isLoopChannel(transport)) transport.driverLoop.stepNow();
			else await pumpFlushOutbound(this);
		} catch (error) {
			// The driver reports its own transport's end, so a refused step is
			// this session's failure as it stands.
			if (isLoopChannel(transport) && !this.transportClosing) this.recordWireConsequence(error);
			// A taken frame cannot be replayed, and may have left a prefix on
			// the stream. A failed take wrote nothing. A session whose transport
			// already closed caused this failure itself, so `closeTransport`
			// reports nothing more.
			this.closeTransport(this.frameUnwritten ? TRANSPORT_WRITE_FAILED : TRANSPORT_ABANDONED, error);
			throw error;
		}
	}

	recordWireFailure(error: unknown): void {
		if (this.#wireFailure === null) this.#wireFailure = { error };
	}

	recordWireConsequence(error: unknown): void {
		if (this.#wireFailure === null) this.recordWireFailure(error);
		else retainSecondaryFailure(this.#wireFailure.error, error);
	}

	throwWireFailure(): void {
		if (this.#wireFailure !== null) throw this.#wireFailure.error;
	}

	/** Join a terminal result to physical retirement. The session's own failure
	 * comes first, then the first refusal here. If no retirement is in flight,
	 * start it so every rejected close still leaves a committed state. */
	async #joinCloseBarrier(result: Promise<void> = Promise.resolve()): Promise<void> {
		let first: { readonly error: unknown } | null = null;
		try {
			await result;
		} catch (error) {
			first = { error };
		}
		try {
			await (this.#transportClose ?? this.closeTransport());
		} catch (error) {
			if (first === null) first = { error };
		}
		this.throwWireFailure();
		if (first !== null) throw first.error;
	}

	// ── Teardown ────────────────────────────────────────────────────────────────

	async close(options: CloseOptions = {}): Promise<void> {
		const encoded = encodeCloseOptions(options);
		if (this.#closePromise !== null) {
			if (!this.#released && !this.#outbound.closeDelivered) {
				this.#beginClose(encoded);
				if (insideTurn()) {
					void Promise.resolve().then(() => this.#host.scheduleKick());
				} else {
					this.#host.scheduleKick();
				}
			}
			await this.#joinCloseBarrier(this.#closePromise);
			return;
		}
		if (this.#released) {
			await this.#joinCloseBarrier();
			return;
		}
		// The core already ended this session, and its writer is closing the
		// transport after the final frames. Join that instead of asking the
		// core to close a session it retired.
		if (this.#outbound.closeDelivered) {
			await this.#outbound.exited;
			await this.#joinCloseBarrier();
			return;
		}
		// Natural EOF or a transport fault already made the serve pump the one
		// teardown owner. A concurrent explicit close joins that retirement;
		// starting a second FFI close here can queue CLOSE after the pump's
		// action-barrier snapshot and strand its result behind wrapper release.
		if (this.#closing && this.#serving !== null) {
			await this.#joinCloseBarrier(this.#serving);
			return;
		}
		const transport = this.#transport;
		if (isLoopChannel(transport)) {
			await this.#joinCloseBarrier(transport.driverLoop.closeSession(this.#ptr, options));
			return;
		}
		const { promise: closePromise, resolve, reject } = Promise.withResolvers<void>();
		this.#beginClose(encoded);
		this.#closePromise = closePromise;
		this.#closeResolve = resolve;
		this.#closeReject = reject;
		const begin = () => this.#driveClose();
		void (insideTurn() ? Promise.resolve().then(begin) : begin());
		if (this.#serving !== null) {
			await Promise.race([
				settled(closePromise),
				settled(this.#serving),
			]);
			// A simultaneous peer EOF can let the serve pump physically retire
			// the wrapper before an already popped CLOSE action publishes its
			// result. Release is authoritative terminal success for cleanup; do
			// not wait forever on an action that can no longer name this session.
			if (this.#released) {
				this.finishClose(OK);
				await this.#joinCloseBarrier(closePromise);
				return;
			}
		}
		await this.#joinCloseBarrier(closePromise);
	}

	#beginClose(encoded: Uint8Array): void {
		checkHost(hostS.glowcap_host_session_close(this.#ptr, ab(encoded), monotonicNowMs()));
		this.#closing = true;
		// The close call escalates pending-work policy while a close driver may
		// already be parked; wake it so it re-reads progress.
		this.#host.signalCloseActivity();
	}

	async #driveClose(): Promise<void> {
		try {
			while (!this.#released) {
				// Arm the host-level waiter before reading progress (the
				// lost-wakeup discipline). Host-wide activity or another
				// session's deadline may wake this loop early; the re-check
				// makes that harmless.
				const activity = this.#host.armCloseActivity();
				const state = new Uint8Array(4);
				const rc = hostS.glowcap_host_session_close_progress(
					this.#ptr,
					monotonicNowMs(),
					ab(state),
				);
				if (rc !== 0 && rc !== TIMEOUT) checkHost(rc);
				lifecycleClosed(new DataView(state.buffer).getUint32(0, true));
				// Drain what the progress call queued (a spent grace escalates
				// into teardown actions). A drain that ran work signals the
				// armed waiter, so the wait below returns at once and the loop
				// re-checks instead of parking over undrained work.
				await this.tryActions();
				if (!this.#released) await this.#host.waitCloseWake(activity);
			}
			// The close's terminal facts (its session-closed trace record among
			// them) enter the capture ring as the release commits, after this
			// loop's last drain. Flush them with the close, the same drain the
			// Host's own close runs before its ring dies: an idle host has no
			// next drain, and a trace consumer would otherwise hear this close
			// only when unrelated activity happened by.
			traceDrainHost(this.#host.raw);
		} catch (error) {
			// Recorded before the release names the output this close leaves behind.
			this.recordWireConsequence(error);
			this.#closeReject?.(error);
			this.#closeResolve = null;
			this.#closeReject = null;
		}
	}

	/** Settle an explicit close with `result`. A refused one, such as a spent
	 * grace, is the session's `failure`, so serve and every close report it. */
	finishClose(result: number, failure = closeFailure(result)): void {
		if (this.#closeTimer !== null) clearTimeout(this.#closeTimer);
		const resolve = this.#closeResolve;
		const reject = this.#closeReject;
		this.#closeResolve = null;
		this.#closeReject = null;
		if (failure !== null) this.recordWireFailure(failure);
		if (this.#wireFailure !== null) reject?.(this.#wireFailure.error);
		else resolve?.();
	}

	/** Keep the partner abort before a release frees the handle that holds
	 * it. A failed read fails no session and never blocks the release. */
	retainPartnerAbort(): void {
		if (this.#released || this.#partnerAbortLost) return;
		try {
			this.#partnerAbort = readPartnerAbort(this.#ptr);
		} catch (error) {
			this.#partnerAbortLost = true;
			this.#host.recordCallerlessBindingFailure("host.release", error);
		}
	}

	/** Close the channel now and settle with its outcome, or refuse with
	 * TIMEOUT at the deadline: every close joins this promise, so a channel
	 * whose own `close` never settles would hold them all. Time the writer
	 * already spent waiting on the partner counts. A refusal after the
	 * deadline has no caller left and is recorded. A loop-backed session's
	 * driver keeps the deadline instead. */
	async #closeChannel(): Promise<void> {
		if (this.#closeTimer !== null) clearTimeout(this.#closeTimer);
		const transport = this.#transport;
		if (isLoopChannel(transport)) return transport.finishClosed(this.#wireFailure);
		const closing = transport.close();
		if (closing == null) return;
		let expired = false;
		let timer: ReturnType<typeof setTimeout> | undefined;
		const deadline = new Promise<void>((_resolve, reject) => {
			timer = setTimeout(() => {
				expired = true;
				reject(new GlowcapError(TIMEOUT, "the channel did not finish closing before its deadline"));
			}, this.#closeTimeLeft());
		});
		const observed = closing.catch((error: unknown) => {
			if (!expired) throw error;
			recordProcessBindingFailure("session.channel.late-close", error);
		});
		try {
			await Promise.race([observed, deadline]);
		} finally {
			clearTimeout(timer);
		}
	}

	ffiOwnerDidRelease(failure: GlowcapError | null = null): Promise<void> {
		if (this.#released) return this.#transportClose ?? Promise.resolve();
		if (failure !== null) this.recordWireConsequence(failure);
		this.#closing = true;
		this.#outbound.stop();
		this.#released = true;
		this.#ended.resolve();
		this.#releasePending = false;
		const ptr = this.#ptr;
		this.#ptr = NULL;
		this.#host.unregisterSession(ptr, this.#session);
		if (this.#transportClose == null) {
			this.#transportClose = this.#closeChannel();
			this.#host.trackSessionRetirement(this.#transportClose);
		}
		this.#notifyCloseListeners();
		return this.#transportClose;
	}

	/** The spent grace that a loop session's serve and closes all report. */
	graceSpent(): GlowcapError {
		const first = this.#wireFailure?.error;
		if (first instanceof GlowcapError) return first;
		const spent = finishGraceSpent();
		this.recordWireConsequence(spent);
		return spent;
	}

	ffiTransportDidClose(error: GlowcapError | null): Promise<void> {
		if (error !== null) this.recordWireConsequence(error);
		return this.closeTransport();
	}

	closeTransport(end: number = TRANSPORT_ABANDONED, error?: unknown): Promise<void> {
		this.#closing = true;
		this.#outbound.stop();
		if (this.#transportClose == null) {
			this.#transportClose = this.#closeChannel();
			this.#host.trackSessionRetirement(this.#transportClose);
			void settled(this.#transportClose);
		}
		this.#notifyCloseListeners();
		const transportClose = this.#transportClose;
		if (this.#released || this.#releasePending) return transportClose;
		const ptr = this.#ptr;
		const transport = this.#transport;
		const commitRelease = () => {
			try {
				this.retainPartnerAbort();
				if (isLoopChannel(transport)) transport.driverLoop.ffiSessionRelease(ptr);
				else {
					reportTransportClosed(this, end, error);
					const rc = hostS.glowcap_host_session_release(ptr);
					// A refused release never succeeds later, so this session retires.
					if (rc !== OK) {
						this.#host.recordCallerlessBindingFailure("host.release", hostError(releaseResultCode(rc)));
					}
				}
			} catch (error) {
				this.#releasePending = false;
				throw error;
			}
			this.#released = true;
			this.#ended.resolve();
			this.#releasePending = false;
			this.#host.unregisterSession(ptr, this.#session);
			this.#ptr = NULL;
			// The released session is retired close-relevant state; wake any
			// parked close driver.
			this.#host.signalCloseActivity();
			this.#host.scheduleKick();
		};
		this.#releasePending = true;
		if (insideTurn()) {
			this.#host.parkRelease(commitRelease);
		} else {
			commitRelease();
		}
		return transportClose;
	}

	guardOpen(): void {
		if (this.#released) {
			throw new GlowcapError(CLOSED, "connection closed");
		}
	}
}
