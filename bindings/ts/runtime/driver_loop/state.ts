import { CLOSED, INTERNAL } from "@glowcap/abi";
import { asGlowcapError, GlowcapError } from "../errors.ts";
import { Host } from "../host.ts";
import type { HostFinalizerState } from "../host/finalizer.ts";
import { driverRelease } from "../internal/driver_failure.ts";
import { NULL, type Ptr } from "../internal/ffi/runtime.ts";
import { type CloseOptions } from "../lifecycle.ts";
import { type DriverLoopHandle, Session } from "../session.ts";
import { type DriverLoopFinalizerState, registerDriverLoopFinalizer, retireDriverLoopFinalizer } from "./finalizer.ts";
import { parker } from "./parker.ts";
import { clearProgressClock, type DriverProgressTimer } from "./progress_clock.ts";
import { TerminalDriverRelease } from "./terminal_release.ts";

export const utf8Encoder = new TextEncoder();

export function loopClosedError(): GlowcapError {
	return new GlowcapError(CLOSED, "the loop is closed");
}

interface DialWaiter {
	resolve: (session: Ptr) => void;
	reject: (error: GlowcapError) => void;
}

export interface ListenerWaiter {
	resolve: (listener: bigint) => void;
	reject: (error: GlowcapError) => void;
	onAbort?: () => void;
}

export abstract class DriverLoopState implements DriverLoopHandle {
	abstract stepNow(): void;
	abstract scheduleStep(): void;
	abstract settleStep(): Promise<void>;
	abstract ffiSessionRelease(ptr: Ptr): void;
	abstract serveSession(ptr: Ptr): void;
	abstract claimReferenceExporter(reference: Uint8Array): Ptr | null;
	abstract closeSession(ptr: Ptr, options?: CloseOptions): Promise<void>;
	abstract close(options?: CloseOptions): Promise<void>;
	abstract adoptSession(ptr: Ptr): Session;
	protected abstract _dispatchEvents(): boolean;
	protected abstract _settleListener(
		listener: bigint,
		waiter: ListenerWaiter,
		result: { ready: true } | { error: GlowcapError },
	): void;
	protected abstract _dispatchCommittedEvents(): void;
	protected abstract _advanceClosingListeners(): void;
	protected abstract _finishListenerClose(
		listener: bigint,
		reason?: GlowcapError,
		rejectAccepts?: boolean,
	): void;
	protected _h: Ptr;
	private _finalizerState: DriverLoopFinalizerState | null = null;
	protected readonly _wrapper: Host;
	protected get _released(): boolean {
		return this._h === NULL;
	}
	#teardownReleases: Array<() => void> | undefined;
	protected _terminalFailure: GlowcapError | null = null;
	protected _terminalRelease: TerminalDriverRelease | null = null;
	protected _stepping = false;
	protected _stepScheduled = false;
	// A stepping pass reached `BINDING_LOOP_STEP_BURST` and posted the wake.
	// The parker clears it once the runtime's event loop has turned.
	protected _passSpent = false;
	protected _scheduledStep: Promise<void> | null = null;
	protected _parkExited: Promise<void> | null = null;
	protected _closing: Promise<void> | null = null;
	protected _progressTimer: DriverProgressTimer = null;
	protected _closeRequested = false;
	// Keep pumping readiness through graceful close. A terminal failure
	// stops immediately, even when another step has drained the driver's fd.
	#parkStop = false;
	// OPENED/ACCEPTED handles cross one event-to-wrapper ownership window. A
	// true value records SESSION_CLOSED arriving before adoption; the pointer
	// remains valid until the wrapper claims or the binding releases it.
	protected readonly _unclaimedSessions: Map<
		Ptr,
		| { readonly kind: "open" }
		| { readonly kind: "closed"; readonly error: GlowcapError | null }
	> = new Map();
	protected readonly _sessionCloses: Map<Ptr, {
		readonly promise: Promise<void>;
		readonly resolve: () => void;
		readonly reject: (error: GlowcapError) => void;
	}> = new Map();
	protected readonly _pendingDials: Map<bigint, DialWaiter> = new Map();
	protected readonly _pendingListeners: Map<bigint, ListenerWaiter> = new Map();
	protected readonly _accepts: Map<bigint, Ptr[]> = new Map();
	protected readonly _acceptWaiters: Map<
		bigint,
		Array<{
			readonly resolve: (session: Ptr | null) => void;
			readonly reject: (error: GlowcapError) => void;
		}>
	> = new Map();
	protected readonly _listeners: Set<bigint> = new Set();
	protected readonly _closingListeners: Map<bigint, GlowcapError> = new Map();
	protected readonly _listenerCloses: Map<bigint, {
		readonly promise: Promise<void>;
		readonly resolve: () => void;
		readonly reject: (error: GlowcapError) => void;
	}> = new Map();
	// A loop step may deliver for any session. The step carrier supplies the
	// wrapper Host; each callback turn supplies its actual ingress session.
	protected constructor(handle: Ptr, wrapper: Host) {
		this._h = handle;
		this._wrapper = wrapper;
	}

	protected _armFinalizer(host: HostFinalizerState): void {
		this._finalizerState = registerDriverLoopFinalizer(this, this._h, host);
	}

	parkWantsExit(): boolean {
		return this.#parkStop || this._released;
	}

	protected _stopPark(): void {
		if (this.#parkStop) return;
		this.#parkStop = true;
		if (this._parkExited != null) parker.wake();
	}

	protected _guardHandle(): void {
		if (this._terminalFailure != null) throw this._terminalFailure;
		if (this._released) throw loopClosedError();
	}

	/** Make one background drive failure terminal and observable to every
	 * binding waiter before releasing the loop-owned graph. */
	protected _failBackground(error: unknown): void {
		this._failBackgroundWithRelease(error);
	}

	protected _failBackgroundWithRelease(error: unknown, initialOutcome?: ReturnType<typeof driverRelease>): void {
		if (this._terminalFailure != null) return;
		const failure = asGlowcapError(error, INTERNAL, "driver loop failed");
		this._terminalFailure = failure;
		this._stopPark();
		this._progressTimer = clearProgressClock(this._progressTimer);
		for (const waiter of this._pendingDials.values()) waiter.reject(failure);
		this._pendingDials.clear();
		for (const waiter of this._pendingListeners.values()) {
			waiter.onAbort?.();
			waiter.reject(failure);
		}
		this._pendingListeners.clear();
		for (const waiter of this._sessionCloses.values()) waiter.reject(failure);
		this._sessionCloses.clear();
		for (const waiters of this._acceptWaiters.values()) {
			for (const waiter of waiters) waiter.reject(failure);
		}
		this._acceptWaiters.clear();
		this._accepts.clear();
		for (const waiter of this._listenerCloses.values()) waiter.reject(failure);
		this._listenerCloses.clear();
		this._listeners.clear();
		this._closingListeners.clear();
		this._unclaimedSessions.clear();
		this._wrapper.failPendingVows(failure);
		this._wrapper.signalCloseActivity();

		if (this._released) return;
		const wrapper = this._wrapper;
		wrapper.prepareLoopTeardown();
		const handle = this._h;
		this._terminalRelease = new TerminalDriverRelease(
			failure,
			() => driverRelease("driver-loop.background.release", handle),
			() => {
				this._retireDriver();
				return wrapper.finishLoopTeardown(failure);
			},
			initialOutcome,
		);
	}

	/** Keep a provider's FFI callbacks alive until the C driver is released,
	 * after which no provider callback can run. Each `release` runs once at
	 * that point, on the ordinary close and on a background failure. A
	 * throwing release is recorded as a callerless binding failure on the
	 * wrapper Host and never thrown. A loop collected without `close()` frees
	 * its driver through the finalizer and never runs these releases, so the
	 * callbacks of such a loop stay open. */
	retainUntilTeardown(release: () => void): void {
		(this.#teardownReleases ??= []).push(release);
	}

	/** Both close paths retire the handle before running any provider callback. */
	protected _retireDriver(): void {
		retireDriverLoopFinalizer(this, this._finalizerState);
		this._finalizerState = null;
		this._h = NULL;
		const releases = this.#teardownReleases;
		if (releases == null) return;
		this.#teardownReleases = undefined;
		for (const release of releases) {
			try {
				release();
			} catch (error) {
				this._wrapper.recordCallerlessBindingFailure("driver-loop.teardown.release", error);
			}
		}
	}

	/** The exact Host wrapper transferred into this loop. */
	wrapperHost(): Host {
		return this._wrapper;
	}
}
