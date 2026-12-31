// The CapTP host: multi-session CapTP product over the byte-fed host archive
// (libglowcap_host). Goblins' `mycapn` is two roles: the product maps
// to this `Host`, the router tables map to `engine.Node` that the host owns, and never
// a single-type equation. The `GlowcapHost` owns every decision: the retained
// identity, live-session directory, routing, transparent three-party
// redemption, and the gifter half's origination. What lives here is only what
// the embedder contract leaves to the binding: the host handle, the
// session-pointer → `Session` registry the action drain routes by, the vow table
// the drain's SETTLE/FAIL arms settle, the serialized action drain itself,
// gift-id entropy, and explicitly installed byte-channel connectors. The
// action decode+execute switch lives in `action.ts`; the pump lives in
// `pump.ts`; the dial executor lives in `dial.ts`. `session.ts` owns the
// `Session` they act on. `mod.ts` re-exports the public `Host`.

import { CLOSED, HOST_MEMORY_RETRY_MS, OK, releaseResultCode, releaseResultConsumed } from "@glowcap/abi";
import { parkActions, runAction } from "../action.ts";
import { checkHost, GlowcapError, hostError } from "../errors.ts";
import { drainFinalizerRetries } from "../finalizer_retry.ts";
import { refStruct } from "../abi_value.ts";
import { hostS } from "../internal/ffi/host.ts";
import { outU64 } from "../internal/seam.ts";
import { NULL } from "../internal/ffi/runtime.ts";
import { RemotePromise, retainPromiseId } from "../promise.ts";
import { settled } from "../settled.ts";
import { traceDrainHost } from "../trace.ts";
import { monotonicNowMs } from "../lifecycle.ts";
import { insideTurn } from "../trampoline.ts";
import { type Argument, Ref } from "../value.ts";
import { HostApplication } from "./application.ts";
import { hostGc, MAX_UNOBSERVED_OUTCOMES, type VowOutcome } from "./state.ts";

async function yieldToRuntime(): Promise<void> {
	const scheduler: unknown = Reflect.get(globalThis, "scheduler");
	if (scheduler instanceof Object && "yield" in scheduler && typeof scheduler.yield === "function") {
		await scheduler.yield();
		return;
	}

	await new Promise<void>((resolve) => {
		const channel = new MessageChannel();
		channel.port1.onmessage = () => {
			channel.port1.close();
			channel.port2.close();
			resolve();
		};
		channel.port2.postMessage(undefined);
	});
}

export abstract class HostDrive extends HostApplication {
	/** Where the Host writes how long may pass before it is given the time
	 * again. */
	private readonly _memoryWait = new Uint8Array(8);

	// ── The vow table ──────────────────────────────────────────────────────────

	/** Reject every pending vow with one loop failure before loop teardown
	 * clears the table. A later observation receives the same failure. */
	failPendingVows(error: GlowcapError): void {
		if (this._terminalVowFailure == null) this._terminalVowFailure = error;
		for (const [vow, row] of this._vows) {
			this._vows.delete(vow);
			if (row.state.tag === "awaited") row.state.waiter.reject(error);
			else if (row.state.tag === "settled" && "ok" in row.state.outcome) {
				hostGc(this).discardArgument(row.state.outcome.ok);
			}
		}
		this.clearVowRows();
	}

	/** Record a freshly minted vow so the drain can route its completion. Must
	 * run in the same synchronous block as the minting FFI call, so no drain
	 * can pop the completion first. Binding-internal. */
	vowMinted(vow: bigint, trackGc = false): void {
		this._vows.set(vow, { state: { tag: "minted" }, trackGc });
	}

	trackVowOutcome(vow: bigint): void {
		const row = this._vows.get(vow);
		if (row) row.trackGc = true;
	}

	/** Only the observer needs finalizers. Until delivery the table owns
	 * the entire outcome, including replies that will never be observed. */
	#observe(trackGc: boolean, outcome: VowOutcome): { ok: Argument } | { err: unknown } {
		if (trackGc && "ok" in outcome) {
			const gc = hostGc(this);
			try {
				gc.trackArgument(outcome.ok);
			} catch (err) {
				gc.discardArgument(outcome.ok);
				return { err };
			}
		}
		return outcome;
	}

	/** The vow's eventual outcome: the fulfilled wire value, or a rejection:
	 * `VowBroken` for a partner break, the typed CLOSED `GlowcapError` when the
	 * settle was the disconnect's own break. Settles immediately from the
	 * recorded state when the outcome already landed. Binding-internal. */
	awaitVow(vow: bigint): Promise<Argument> {
		const row = this._vows.get(vow);
		if (row === undefined) {
			if (this._terminalVowFailure != null) {
				return Promise.reject(this._terminalVowFailure);
			}
			// Evicted (never awaited until past the cap) or never minted here.
			return Promise.reject(
				new GlowcapError(CLOSED, "the vow's outcome is gone (unobserved past the cap)"),
			);
		}
		if (row.state.tag !== "settled") {
			// Minted or re-awaited: (re)park a waiter. A prior awaited waiter is
			// replaced here.
			return new Promise<Argument>((resolve, reject) => {
				row.state = { tag: "awaited", waiter: { resolve, reject } };
			});
		}
		this._vows.delete(vow);
		this.forgetUnobserved(vow);
		const outcome = this.#observe(row.trackGc, row.state.outcome);
		return "ok" in outcome ? Promise.resolve(outcome.ok) : Promise.reject(outcome.err);
	}

	/** The drain's settle arms: fire the waiter, or record the outcome for a
	 * late observation (bounded FIFO: an outcome nobody ever awaits is evicted
	 * at the cap). Binding-internal: `action.ts` calls it. */
	settleVow(vow: bigint, outcome: VowOutcome): void {
		const row = this._vows.get(vow);
		if (row === undefined) {
			if ("ok" in outcome) hostGc(this).discardArgument(outcome.ok);
			return;
		}
		const previous = row.state;
		if (previous.tag === "awaited") {
			this._vows.delete(vow);
			const result = this.#observe(row.trackGc, outcome);
			if ("ok" in result) previous.waiter.resolve(result.ok);
			else previous.waiter.reject(result.err);
			return;
		}
		// Minted, or an already-settled row re-settled: hold for a late observation.
		row.state = { tag: "settled", outcome };
		this._unobserved.add(vow);
		if (this._unobserved.size > MAX_UNOBSERVED_OUTCOMES) {
			// Advance one iterator across consecutive evictions. Restarting from
			// the beginning scans the deleted prefix of the set on every reply.
			const oldest = this._oldestUnobserved ??= {
				iterator: this._unobserved.values(),
				remaining: MAX_UNOBSERVED_OUTCOMES,
			};
			const evicted = oldest.iterator.next();
			if (!evicted.done) this.abandonVow(evicted.value);
		}
		// A replacement also retires the stored, unexposed projection after the
		// table relinquishes it, before scheduling any cleanup progress.
		if (previous.tag === "settled" && "ok" in previous.outcome) {
			hostGc(this).discardArgument(previous.outcome.ok);
		}
	}

	/** Keep the cursor across small dips below capacity. Retire it after a
	 * window of removals or when the backlog drains, so it cannot pin old
	 * set storage through arbitrary insert/delete churn. */
	private forgetUnobserved(vow: bigint): void {
		if (!this._unobserved.delete(vow)) return;
		const oldest = this._oldestUnobserved;
		if (oldest && (--oldest.remaining === 0 || this._unobserved.size <= MAX_UNOBSERVED_OUTCOMES / 2)) {
			this._oldestUnobserved = undefined;
		}
	}

	/** Drop completion state after the last public promise wrapper dies. */
	abandonVow(vow: bigint): void {
		const row = this._vows.get(vow);
		this._vows.delete(vow);
		this.forgetUnobserved(vow);
		if (row?.state.tag === "settled" && "ok" in row.state.outcome) {
			hostGc(this).discardArgument(row.state.outcome.ok);
		}
	}

	// ── The action drain (the one loop rule) ──────────────────────────────────

	/** Park a session's release, which the Host refuses inside a behavior; the next
	 * drain (the head of `kickActions`, or the feed's unwind) runs it where
	 * it is legal. Binding-internal. */
	parkRelease(release: () => void): void {
		this._parkedReleases.push(release);
	}

	/** Retire an application projection hidden by a failed observation. */
	discardGcArgument(value: Argument): void {
		hostGc(this).discardArgument(value);
	}

	/** Keep an independent occurrence of a reference or far answer from this Host.
	 * Releasing either wrapper leaves the other usable. The returned occurrence
	 * is collected when unreachable, even when ordinary Session GC is off. */
	retain(ref: Ref | RemotePromise): Ref {
		if (ref instanceof RemotePromise) return hostGc(this).adoptRef(retainPromiseId(this.raw, this, ref));
		const out = new Uint8Array(8);
		checkHost(hostS.glowcap_host_ref_retain(this.raw, refStruct(ref), out));
		return hostGc(this).adoptRef(outU64(out));
	}

	/** Give back one occurrence. A successful release spends only this wrapper. */
	release(ref: Ref): void {
		const rc = hostGc(this).releaseRef(this.raw, ref);
		if (rc !== OK) {
			const failure = hostError(releaseResultCode(rc));
			if (!releaseResultConsumed(rc)) throw failure;
			this.recordCallerlessBindingFailure("host.release", failure);
		}
		this.scheduleKick();
	}

	trackVow(handle: object, vow: bigint): void {
		hostGc(this).trackVow(handle, vow);
	}

	parkVowRelease(vow: bigint): void {
		hostGc(this).parkVow(vow);
	}

	drainGc(): void {
		hostGc(this).drainGc();
	}

	disarmGc(ref: Ref): void {
		hostGc(this).disarm(ref);
	}

	/** Run every parked release, always outside a callback frame where the C
	 * tier accepts them. Called at the head of `kickActions` and right after a
	 * feed returns. Binding-internal. */
	drainParkedReleases(): void {
		if (insideTurn()) return;
		drainFinalizerRetries();
		const ranAny = this._parkedReleases.length > 0;
		while (this._parkedReleases.length > 0) {
			const pending = this._parkedReleases.splice(0);
			for (const release of pending) {
				try {
					release();
				} catch (error) {
					this.recordCallerlessBindingFailure("host.release", error);
				}
			}
		}
		// A parked release retires an FFI session or Host handle, which is
		// close-relevant state; wake any parked close driver to re-check.
		if (ranAny) this.signalCloseActivity();
	}

	/** How many releases are parked on this host. It is test observability for the
	 * mid-turn close park. Binding-internal. */
	pendingReleaseCount(): number {
		return this._parkedReleases.length;
	}

	/** Pop and honor every pending embedder action. Reentrant on purpose: DIAL
	 * starts its connection task without awaiting establishment, and that task's
	 * start-session FLUSH re-enters this drain independently. Actions are
	 * popped and decoded first (`parkActions` over `glowcap_host_next_action`,
	 * each copied out before the next pop frees its views) and awaited after
	 * the pops, so async I/O never runs while a borrowed view is live.
	 * Re-parks until empty: a NEED_GIFT_ID's `provide_gift_id` can queue FLUSH
	 * legs after a full pop round (same as Racket's `drain-host-actions!`). A
	 * no-op inside a hosted turn: the host refuses the driving verbs there,
	 * and everything the turn enqueued pumps when the enclosing feed unwinds
	 * into this same drain. */
	private _drainOnce(): Promise<void> {
		if (this._driverLoop != null) {
			// The driver loop is the one drain on an adopted Host (ADR-0024):
			// the kick becomes a scheduled loop step, which runs the parked
			// releases and the GC drain at its own head. Inside a turn it must
			// defer past the enclosing feed; outside one, join that deferred step
			// so verbs whose contract includes a flush do not return early.
			if (insideTurn()) {
				this._driverLoop.scheduleStep();
				return Promise.resolve();
			}
			this.drainParkedReleases();
			return this._driverLoop.settleStep();
		}
		if (insideTurn()) return Promise.resolve();
		// Parked releases run first, before the raw-handle check, because a
		// mid-turn Host.close cleared `_raw` while parking the actual free.
		this.drainParkedReleases();
		if (this._raw === NULL) return Promise.resolve();

		// Register before execution starts. A drain can synchronously cause Host
		// teardown through an action it runs; deferring its body to a microtask
		// closes the admission window before that body can make progress.
		this._drainWaiting = true;
		const drain = Promise.resolve().then(() => {
			this._drainWaiting = false;
			return this._drainActions();
		});
		this._actionDrains.add(drain);
		const retire = () => {
			this._actionDrains.delete(drain);
		};
		void drain.then(retire, retire);
		return drain;
	}

	/** Whether a drain has yet to look at the action queue, or to run what it
	 * took. While none does, every action queued so far has run.
	 * Binding-internal. */
	get drainPending(): boolean {
		return this._drainWaiting || this._runningBatches > 0 || this._drainRetry !== null;
	}

	/** The retry of a failed drain, or null while drains succeed.
	 * Binding-internal. */
	get drainRetry(): Promise<void> | null {
		return this._drainRetry;
	}

	/** Run every queued action. After a failed drain, settle when a retry has
	 * run them. Binding-internal. */
	async kickActions(): Promise<void> {
		await this.tryActions();
		if (this._drainRetry !== null) await this._drainRetry;
	}

	/** Make one drain, which a waiting retry covers. A drain that fails is this
	 * Host's failure, and its retry goes on after this returns. A driver loop
	 * drains for itself, so its refusal is thrown. Binding-internal. */
	async tryActions(): Promise<void> {
		if (this._drainOwed) return this.drainParkedReleases();
		try {
			await this._drainOnce();
		} catch (error) {
			if (this._driverLoop != null) throw error;
			this._drainFailed(error);
		}
	}

	/** Keep one retry for the whole Host. `takeFailures` reports the first
	 * failure, and the repeats are the same shortage. */
	private _drainFailed(error: unknown): void {
		this._drainOwed = true;
		if (this._drainRetry === null) {
			this.recordCallerlessBindingFailure("host.drain", error);
			this._drainRetry = this._retryDrains();
		}
		for (const session of this._sessions.values()) session.boundRetainedClose();
	}

	/** The next tick of this Host's one retry timer, which runs only while
	 * something waits for it. Each tick makes the kept releases again, and other
	 * waiters try their own work when it settles. Waiting holds back nothing
	 * else. Settles early when the Host is released. Binding-internal. */
	retryTick(): Promise<void> {
		return this._retryTick ??= new Promise<void>((resolve) => {
			this._endRetryTick = () => {
				clearTimeout(timer);
				this._retryTick = null;
				resolve();
			};
			const timer = setTimeout(() => {
				this._endRetryTick();
				try {
					hostGc(this).drainGc();
				} catch (error) {
					this.recordCallerlessBindingFailure("host.release", error);
				}
				// A feed the Host refused for memory arms this tick and runs no
				// drain, so the tick gives the Host the time.
				this._measureMemoryWait();
			}, HOST_MEMORY_RETRY_MS);
		});
	}

	/** The retry rule `glowcap_host_next_action` states. */
	private async _retryDrains(): Promise<void> {
		do {
			await this.retryTick();
			this._drainOwed = false;
			try {
				if (this._driverLoop == null) await this._drainOnce();
			} catch (error) {
				this._drainFailed(error);
			}
			// A drain that failed beside this one owes another.
		} while (this._drainOwed);
		this._drainRetry = null;
		// Close drivers do not wait for a retry, so this wakes them.
		this.signalCloseActivity();
	}

	/** Schedule an unowned action drain. A drain that has not started covers
	 * every kick before it, so a burst shares one. */
	scheduleKick(): void {
		if (this._drainWaiting && this._driverLoop == null) {
			this.drainParkedReleases();
			return;
		}
		// tolerant: a failed drain is already recorded, and a failed step is the
		// loop's own terminal failure, which its verbs and its close report.
		void settled(this.tryActions());
	}

	/** Give the Host the time, as `glowcap_host_memory_progress` asks, so it
	 * can end a session when input has stayed refused for memory as long as it
	 * waits. A drain and a retry tick both come here. While the Host measures a
	 * wait the tick runs, and a drain the Host says is due is scheduled at
	 * once. */
	private _measureMemoryWait(): void {
		// A driver loop gives the time to a Host it has taken.
		if (this._raw === NULL || this._driverLoop != null) return;
		let wait: bigint;
		try {
			checkHost(hostS.glowcap_host_memory_progress(this._raw, monotonicNowMs(), this._memoryWait));
			wait = new DataView(this._memoryWait.buffer).getBigInt64(0, true);
		} catch (error) {
			this.recordCallerlessBindingFailure("host.memory", error);
			return;
		}
		if (wait < 0n) return;
		if (wait === 0n) return this.scheduleKick();
		void this.retryTick();
	}

	protected async _drainActions(): Promise<void> {
		// A publication schedules this byte-fed drain as a microtask. Listener
		// adoption can transfer the still-quiescent Host before that microtask
		// starts; all unpopped work transfers with it, so the stale owner must
		// stand down instead of calling next_action on a driver-owned Host.
		if (this._raw === NULL || this._driverLoop != null) return;
		// The live trace's capture ring drains on the same unwind as the action
		// queue: both are host effects the embedder pops, and popping them
		// together is what keeps a queued fact from waiting on the next verb.
		traceDrainHost(this._raw);
		// A release refused for want of memory or room is tried again here.
		hostGc(this).drainGc();
		while (true) {
			if (this._raw === NULL || this._driverLoop != null) return;
			// The FFI drain resumes queued Host work before it pops the first
			// external action, so behaviors may run inside this call.
			const { actions, yielded, failure } = parkActions(this);
			if (actions.length === 0 && !yielded && failure == null) return this._measureMemoryWait();
			this._runningBatches++;
			for (const action of actions) {
				if (this._raw === NULL) break;
				// The pop consumed this action, so no retry runs it again. The
				// actions behind it belong to other, live sessions.
				try {
					await runAction(this, action);
				} catch (error) {
					this.recordCallerlessBindingFailure("host.action", error);
				}
			}
			this._runningBatches--;
			// A drained batch may have advanced close-relevant state (FLUSH,
			// CLOSE, SETTLE, dial retirement); wake any parked close driver.
			// Signaling only when work ran keeps a close driver's own no-op
			// kicks from waking the waiter it just armed.
			if (actions.length > 0) this.signalCloseActivity();
			if (failure != null) throw failure.error;
			if (yielded) {
				if (this._raw === NULL) return;
				this._drainWaiting = true;
				await yieldToRuntime();
				this._drainWaiting = false;
			}
		}
	}
}
