// The driver archive's TypeScript face (ADR-0024): `DriverLoop` parks the
// runtime on the loop's one readiness descriptor, steps with a zero timeout on
// the JavaScript thread when it signals or when a Host verb kicks, and drains
// the one event queue: dial outcomes into promises, accepted sessions into a
// queue, completions into the adopted wrapper Host's vow table.
//
// This tier owns generic dial/listen/event lifecycle. Transport archives
// contribute provider packages explicitly at the product edge that selects them.
//
// Parking: the readiness descriptor is a kernel readiness set (epoll/kqueue),
// which no runtime socket wrapper can read as a stream, so the park is one
// off-thread `poll(2)` on a dup of it through the runtime's nonblocking FFI.
// That is why this tier needs `ffi.offloadsBlockingCalls()`: a runtime whose
// FFI stays on the JavaScript thread (Bun's, the wasm adapter's) cannot park,
// and callers fail closed instead of selecting a second listener or dial path.
// Every step runs synchronously on the JavaScript thread because behavior
// trampolines fire inside it; provider starts are nonblocking, and readiness
// drives connect completion and CapTP handshakes through later steps.

import {
	BINDING_LOOP_STEP_BURST,
	HOST_ACTION_FAIL,
	HOST_ACTION_SETTLE,
	INTERNAL,
	INVALID_ARGUMENT,
	OK,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { GlowcapError, vowFailure } from "../errors.ts";
import { decodeDriverEvent, type LoopEvent } from "../internal/driver_event.ts";
import { addDriverProvider, checkDriver, driverFailureError } from "../internal/driver_failure.ts";
import { loopS } from "../internal/ffi/driver.ts";
import { L } from "../internal/layout.ts";
import { ab } from "../internal/seam.ts";
import { traceDrainHost } from "../trace.ts";
import { enterDeliver, exitDeliver, insideTurn } from "../trampoline.ts";
import { settled } from "../settled.ts";
import { Parker, parkerLibc } from "./parker.ts";

import { DriverLoopLifecycle } from "./lifecycle.ts";
import { type ListenerWaiter, loopClosedError, utf8Encoder } from "./state.ts";

/** The process's one parker, shared by every loop. */
const parker = new Parker(parkerLibc);

export abstract class DriverLoopDrive extends DriverLoopLifecycle {
	// ── Extension transports ──────────────────────────────────────────────────

	/** Install one archive-owned provider inside the dynamic extent in which
	 * its construction owner is live. The registrar rejects capture and reuse. */
	installProvider(
		prepare: (register: (packageBytes: Uint8Array) => void) => void,
	): void {
		this._guardHandle();
		let active = true;
		let registered = false;
		const register = (packageBytes: Uint8Array): void => {
			if (!active || registered) {
				throw new GlowcapError(INVALID_ARGUMENT, "provider registrar is no longer active");
			}
			addDriverProvider(
				(provider, out) => loopS.glowcap_driver_add_provider(this._h, provider, out),
				packageBytes,
			);
			registered = true;
		};
		try {
			prepare(register);
			if (!registered) {
				throw new GlowcapError(
					INVALID_ARGUMENT,
					"provider installer registered no package",
				);
			}
		} finally {
			active = false;
		}
	}

	/** Ask the FFI provider registry whether `transport` is owned. */
	hasTransport(transport: string): boolean {
		this._guardHandle();
		const name = utf8Encoder.encode(transport);
		const present = new Uint8Array(1);
		checkDriver(loopS.glowcap_driver_has_transport(
			this._h,
			ab(name),
			BigInt(name.length),
			ab(present),
		));
		return present[0] !== 0;
	}

	// ── Parking and stepping ───────────────────────────────────────────────────

	/** Arm the readiness descriptor and park on it: from here the loop steps
	 * whenever FFI work is ready. Idempotent. */
	start(): void {
		this._guardHandle();
		if (this._parkExited != null) return;
		const out = new Uint8Array(4);
		checkDriver(loopS.glowcap_driver_readiness_fd(this._h, ab(out)));
		const fd = new DataView(out.buffer).getInt32(0, true);
		const dup = parker.duplicate(fd);
		this._parkExited = parker.join(this, dup, (error) => this._failBackground(error));
		// Drain anything already pending before the first signal.
		try {
			this.stepNow();
		} catch (error) {
			this._failBackground(error);
			throw this._terminalFailure ?? error;
		}
	}

	/** Whether the shared parker should retire this loop's row. */
	parkWantsExit(): boolean {
		return this._parkStop || this._released;
	}

	/** Make this loop's readiness descriptor fire, so the shared parker's
	 * current poll returns and its set rebuilds. The wake is one nonblocking
	 * send and completes here, so it never outlives the loop it names.
	 * Binding-internal. */
	parkWake(): void {
		if (this._released) return;
		try {
			checkDriver(loopS.glowcap_driver_wake(this._h));
		} catch (error) {
			this._failBackground(error);
		}
	}

	/** Schedule one loop step soon: how a wrapper verb's kick reaches the
	 * drain. Deferred through a microtask, so a kick from inside a behavior
	 * turn steps only after the enclosing step (or feed) unwinds. */
	scheduleStep(): void {
		if (this._released || this._terminalFailure != null || this._stepScheduled) return;
		this._stepScheduled = true;
		const scheduled = Promise.resolve().then(() => {
			this._stepScheduled = false;
			this.stepNow();
		}).catch((error) => {
			this._failBackground(error);
			throw this._terminalFailure ?? error;
		}).finally(() => {
			if (this._scheduledStep === scheduled) this._scheduledStep = null;
		});
		this._scheduledStep = scheduled;
		// Most scheduling sites are background wakes. `settleStep` below joins
		// the same promise when a caller owns the outcome.
		void settled(scheduled);
	}

	/** Join the deferred step, event dispatch, and trace drain scheduled by a
	 * caller-owned Host verb. */
	settleStep(): Promise<void> {
		if (this._terminalFailure != null) return Promise.reject(this._terminalFailure);
		if (this._released) return Promise.reject(loopClosedError());
		this.scheduleStep();
		return this._scheduledStep ?? Promise.resolve();
	}

	/** The parker's pass. Its poll returned, so the runtime's event loop has
	 * turned since the last pass and a spent one may run again. */
	stepFromPark(): void {
		this._passSpent = false;
		this.stepNow();
	}

	/** Run zero-timeout steps and their events on the driving thread until the
	 * loop is idle. While the parker is running, a pass also stops at
	 * `BINDING_LOOP_STEP_BURST`: a partner or a local actor that keeps every
	 * step productive would otherwise hold the thread, and a step scheduled
	 * through a microtask never lets a timer or a socket run. A pass that
	 * stops at the bound posts the loop's wake and leaves the rest to the
	 * parker. Until the parker's next pass every other caller's pass does
	 * nothing, so the loop runs one bounded pass for each turn of the
	 * runtime's event loop. */
	stepNow(): void {
		if (this._terminalFailure != null) throw this._terminalFailure;
		if (this._released || this._stepping || insideTurn()) return;
		const parked = this._parkExited != null && !this.parkWantsExit();
		if (parked && this._passSpent) return;
		this._stepping = true;
		// Whether any step observed work. This is the loop tier's one step/drain
		// funnel, the park task, `scheduleStep`, the progress clock, and the close
		// drivers all step through here, so signaling on progress here is what
		// wakes a close driver parked on loop activity. Signaling only when work
		// ran keeps a close driver's own quiescent steps from waking the waiter
		// it just armed.
		let progressed = false;
		try {
			const host = this._wrapper;
			let steps = 0;
			while (true) {
				if (parked && steps === BINDING_LOOP_STEP_BURST) {
					// Without the wake the parker may not run the rest, so a
					// refusal fails this pass as a refused step does.
					checkDriver(loopS.glowcap_driver_wake(this._h));
					this._passSpent = true;
					break;
				}
				// The head of the byte-fed kick, one tier up: run parked releases and
				// reclaimed-import releases before every step, so a dropped `Ref`'s
				// op:gc-exports flushes before another wire turn can run.
				host?.drainParkedReleases();
				host?.drainGc();
				// The step is the deliver: behaviors fire inside it, and the bracket
				// latches their turns to this loop's wrapper Host.
				const prev = host != null ? enterDeliver(host) : null;
				let rc: number;
				try {
					rc = loopS.glowcap_driver_step(this._h, 0);
				} finally {
					if (host != null) exitDeliver(prev);
				}
				if (rc === WOULD_BLOCK) break;
				checkDriver(rc);
				steps += 1;
				progressed = true;
				const events = this._popEvents();
				host?.drainParkedReleases();
				if (events.length > 0) this._dispatch(events);
				this._advanceClosingListeners();
			}
		} finally {
			this._stepping = false;
			// Wrapper Host verbs can fill the trace ring before the driver loop
			// reports any step progress. Drain on every legal unwind, like the
			// byte-fed action drain, so those facts do not wait for unrelated I/O.
			traceDrainHost(this._wrapper.raw);
			if (progressed) {
				this._wrapper.signalCloseActivity();
			}
		}
		this._rearmProgressClock();
		this._wrapper?.drainParkedReleases();
	}

	protected _popEvents(): LoopEvent[] {
		const out: LoopEvent[] = [];
		const buf = new Uint8Array(L.DRIVER_EVENT_SIZE);
		while (true) {
			const rc = loopS.glowcap_driver_next_event(this._h, ab(buf));
			if (rc === WOULD_BLOCK) return out;
			checkDriver(rc);
			out.push(decodeDriverEvent(buf));
		}
	}

	protected _dispatch(events: LoopEvent[]): void {
		const host = this._wrapper;
		for (const event of events) {
			switch (event.kind) {
				case "opened": {
					const waiter = this._pendingDials.get(event.operationId);
					this._pendingDials.delete(event.operationId);
					if (waiter == null) {
						this._unclaimedSessions.set(event.session, { kind: "open" });
						this.ffiSessionRelease(event.session);
					} else {
						this._unclaimedSessions.set(event.session, { kind: "open" });
						waiter.resolve(event.session);
					}
					break;
				}
				case "openFailed": {
					const waiter = this._pendingDials.get(event.operationId);
					this._pendingDials.delete(event.operationId);
					waiter?.reject(driverFailureError(event, "dial"));
					break;
				}
				case "listenerReady": {
					if (this._closingListeners.has(event.listener)) break;
					const waiter = this._pendingListeners.get(event.listener);
					if (waiter == null) break;
					this._settleListener(event.listener, waiter, { ready: true });
					break;
				}
				case "listenerFailed": {
					const failure = driverFailureError(event, "listener");
					if (this._closingListeners.has(event.listener)) {
						this._finishListenerClose(event.listener, failure, true);
						break;
					}
					const waiter = this._pendingListeners.get(event.listener);
					if (waiter != null) {
						this._settleListener(event.listener, waiter, {
							error: failure,
						});
					}
					this._finishListenerClose(event.listener, failure, true);
					break;
				}
				case "accepted": {
					const waiters = this._acceptWaiters.get(event.listener);
					const queue = this._accepts.get(event.listener);
					if (waiters == null || queue == null) {
						this._unclaimedSessions.set(event.session, { kind: "open" });
						this.ffiSessionRelease(event.session);
						throw new GlowcapError(
							INTERNAL,
							`accepted session names unknown listener ${event.listener}`,
						);
					}
					this._unclaimedSessions.set(event.session, { kind: "open" });
					const waiter = waiters?.shift();
					if (waiter != null) waiter.resolve(event.session);
					else queue.push(event.session);
					break;
				}
				case "sessionClosed": {
					this._finishSessionCloseIfClosed(event.session);
					const failure = event.primaryResult === OK ? null : driverFailureError(event, "session");
					// The pump's EOF choreography, one tier up: `closeTransport`
					// records local teardown and retires the shell so a later verb
					// refuses CLOSED. The FFI side already broke the far vows and
					// classified their FAIL completions. A session this
					// binding never wrapped (a loop-internal redeem dial) has no
					// shell to retire, so its handle is released here directly.
					const shell = host?.getSession(event.session);
					if (shell != null) void shell.ffiTransportDidClose(failure);
					else if (this._unclaimedSessions.has(event.session)) {
						this._unclaimedSessions.set(event.session, { kind: "closed", error: failure });
					} else {
						this._unclaimedSessions.set(event.session, { kind: "closed", error: failure });
						this.ffiSessionRelease(event.session);
					}
					break;
				}
				case "completion": {
					if (host == null) break;
					const action = event.action;
					if (action.kind === HOST_ACTION_SETTLE) {
						host.settleVow(action.ticket, { ok: action.value });
					} else if (action.kind === HOST_ACTION_FAIL) {
						host.settleVow(action.ticket, {
							err: vowFailure(action.result, action.message, action.cause),
						});
					}
					// FLUSH/CLOSE/DIAL/NEED_GIFT_ID never surface: the loop
					// executes transport-shaped actions internally.
					break;
				}
			}
		}
		host?.drainParkedReleases();
	}

	protected _settleListener(
		listener: bigint,
		waiter: ListenerWaiter,
		result: { ready: true } | { error: GlowcapError },
	): void {
		if (this._pendingListeners.get(listener) !== waiter) return;
		this._pendingListeners.delete(listener);
		waiter.onAbort?.();
		if ("ready" in result) waiter.resolve(listener);
		else waiter.reject(result.error);
	}
}
