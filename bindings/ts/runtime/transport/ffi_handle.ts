import { ffi, NULL, type Ptr } from "../internal/ffi/runtime.ts";

/** Reject a blocking transport call when the active FFI runs on the JavaScript
 * event-loop thread. */
export function requireOffThreadFfi(transport: string, operation: string): void {
	if (ffi.offloadsBlockingCalls()) return;
	throw new Error(
		`glowcap ${transport} ${operation} requires FFI calls to run off the JavaScript event loop; ` +
			"this runtime's FFI executes synchronously",
	);
}

/** How many `SingleFlight` operations may wait in FFI at once in this
 * process. Deno runs at most 32 off-thread calls at a time and queues the rest
 * without telling the caller. A read or an accept waits for as long as its
 * partner stays quiet, so those stop short of that limit. The threads left
 * over serve writes, releases, and the driver loop's readiness wait. */
export const MAX_WAITING_OPERATIONS = 24;

let waitingOperations = 0;

/** Admit one operation over a stateful FFI reader, writer, or listener.
 * Concurrent use has no useful ordering contract and is refused instead of
 * retaining an unbounded queue behind a potentially blocking FFI call. The
 * operation past `MAX_WAITING_OPERATIONS` is refused for the same reason. */
export class SingleFlight {
	#active = false;

	constructor(readonly label: string) {}

	run<T>(body: () => Promise<T>): Promise<T> {
		if (this.#active) {
			return Promise.reject(new Error(`${this.label} already has an operation in flight`));
		}
		if (waitingOperations === MAX_WAITING_OPERATIONS) {
			return Promise.reject(
				new Error(
					`${this.label} refused: ${MAX_WAITING_OPERATIONS} transport reads and accepts are already waiting, ` +
						"the limit for one process",
				),
			);
		}
		this.#active = true;
		waitingOperations++;
		const finish = () => {
			this.#active = false;
			waitingOperations--;
		};
		let result: Promise<T>;
		try {
			result = body();
		} catch (error) {
			finish();
			return Promise.reject(error);
		}
		return result.finally(finish);
	}
}

type CloseOutcome = { ok: true } | { ok: false; error: unknown };

/** Whether FFI release completed, plus the first shutdown/release failure.
 * A failed release means a borrowing parent must remain pinned. */
export type FfiRetirement = {
	released: boolean;
	outcome: CloseOutcome;
};

const noFailure = Symbol("noFailure");
type Failure = typeof noFailure | unknown;

// Synchronous disposal has no waiter. Keep failures available to waitClosed
// without reporting an unhandled rejection in the meantime.
function closeBarrier() {
	const barrier = Promise.withResolvers<void>();
	// best-effort: waitClosed observes the original rejection.
	void barrier.promise.catch(() => {});
	return barrier;
}

class ConsumedReleaseFailure {
	constructor(readonly cause: unknown) {}
}

/** Mark a release failure whose FFI function nevertheless consumed the
 * handle. The close barrier still rejects with `error`, while borrowing
 * parents may retire their lease instead of pinning already-freed storage. */
export function consumedReleaseFailure(error: unknown): never {
	throw new ConsumedReleaseFailure(error);
}

/** Keep an opaque FFI handle alive across off-thread FFI calls. Closing
 * interrupts blocking work first and releases only after every lease returns. */
export class FfiHandle {
	#raw: Ptr;
	#leases = 0;
	#closing = false;
	#releaseStarted = false;
	#failure: Failure = noFailure;
	readonly #label: string;
	readonly #shutdown: ((raw: Ptr) => void) | undefined;
	readonly #release: (raw: Ptr) => void | Promise<void>;
	readonly #retired: (retirement: FfiRetirement) => void;
	readonly #closed = closeBarrier();

	constructor(
		label: string,
		raw: Ptr,
		shutdown: ((raw: Ptr) => void) | undefined,
		release: (raw: Ptr) => void | Promise<void>,
		retired: (retirement: FfiRetirement) => void = () => {},
	) {
		requireOffThreadFfi(label, "FFI handle lifecycle");
		this.#label = label;
		this.#raw = raw;
		this.#shutdown = shutdown;
		this.#release = release;
		this.#retired = retired;
	}

	borrow(): Ptr {
		if (this.#closing || this.#raw === NULL) throw new Error(`${this.#label} handle is closed`);
		return this.#raw;
	}

	/** Retain this handle for a dependent FFI resource. Unlike `borrow`, this
	 * may transfer an already-running operation into a dependent after close was
	 * requested, but never after FFI release has started. */
	retain(): (() => void) | null {
		if (this.#releaseStarted || this.#raw === NULL) return null;
		this.#leases++;
		let retained = true;
		return () => {
			if (!retained) return;
			retained = false;
			this.#leases--;
			this.#finishClose();
		};
	}

	async use<T>(body: (raw: Ptr) => Promise<T>): Promise<T> {
		const raw = this.borrow();
		const releaseLease = this.retain();
		if (releaseLease == null) throw new Error(`${this.#label} handle is closed`);
		try {
			return await body(raw);
		} finally {
			releaseLease();
		}
	}

	close(): void {
		if (this.#closing) return;
		this.#closing = true;
		if (this.#raw !== NULL) {
			try {
				this.#shutdown?.(this.#raw);
			} catch (error) {
				this.#rememberFailure(error);
			}
		}
		this.#finishClose();
	}

	/** Request closure and wait until FFI release and its owner callback have
	 * both completed. Required when the release itself is dispatched off-thread. */
	waitClosed(): Promise<void> {
		this.close();
		return this.#closed.promise;
	}

	#rememberFailure(error: unknown): void {
		if (this.#failure === noFailure) this.#failure = error;
	}

	#finishClose(): void {
		if (!this.#closing || this.#leases !== 0 || this.#releaseStarted) return;
		this.#releaseStarted = true;
		const raw = this.#raw;
		this.#raw = NULL;
		if (raw === NULL) {
			this.#finishRetirement(true);
			return;
		}
		try {
			const pending = this.#release(raw);
			if (pending == null) {
				this.#finishRetirement(true);
			} else {
				void pending.then(
					() => this.#finishRetirement(true),
					(error) => {
						const consumed = error instanceof ConsumedReleaseFailure;
						this.#rememberFailure(consumed ? error.cause : error);
						this.#finishRetirement(consumed);
					},
				);
			}
		} catch (error) {
			const consumed = error instanceof ConsumedReleaseFailure;
			this.#rememberFailure(consumed ? error.cause : error);
			this.#finishRetirement(consumed);
		}
	}

	#finishRetirement(released: boolean): void {
		const outcome: CloseOutcome = this.#failure === noFailure ? { ok: true } : { ok: false, error: this.#failure };
		try {
			this.#retired({ released, outcome });
		} catch (error) {
			this.#rememberFailure(error);
		}
		if (this.#failure === noFailure) {
			this.#closed.resolve();
		} else {
			this.#closed.reject(this.#failure);
		}
	}
}

interface FfiDependent {
	close(): void;
}

/** Own an FFI backend and every child that borrows it. Each adopted child
 * contributes a retention lease, including a child produced by an operation
 * after parent close began. The backend is released only after successful
 * child retirement; a failed child release pins it and reports the failure. */
export class FfiParent<C extends FfiDependent> {
	readonly #ffi: FfiHandle;
	readonly #children = new Map<C, () => void>();
	#closing = false;
	#ffiSettled = false;
	#unsafeToRelease = false;
	#settled = false;
	#failure: Failure = noFailure;
	readonly #closed = closeBarrier();

	constructor(
		label: string,
		raw: Ptr,
		shutdown: ((raw: Ptr) => void) | undefined,
		release: (raw: Ptr) => void | Promise<void>,
	) {
		this.#ffi = new FfiHandle(label, raw, shutdown, release);
	}

	borrow(): Ptr {
		return this.#ffi.borrow();
	}

	use<T>(body: (raw: Ptr) => Promise<T>): Promise<T> {
		return this.#ffi.use(body);
	}

	/** Adopt `child` even when close raced its construction. A rejected late
	 * child is closed here but remains retained until its FFI release settles. */
	adopt(child: C): boolean {
		if (this.#children.has(child)) return !this.#closing;
		const releaseLease = this.#ffi.retain();
		if (releaseLease == null) {
			child.close();
			return false;
		}
		this.#children.set(child, releaseLease);
		if (!this.#closing) return true;
		child.close();
		return false;
	}

	retire(child: C, retirement: FfiRetirement): void {
		const releaseLease = this.#children.get(child);
		if (releaseLease == null) return;
		if (!retirement.outcome.ok) this.#rememberFailure(retirement.outcome.error);
		if (retirement.released) {
			this.#children.delete(child);
			releaseLease();
		} else {
			// The child may still borrow the backend. Keep its lease forever rather
			// than turning a release failure into a parent use-after-free.
			this.#unsafeToRelease = true;
		}
		this.#finishClose();
	}

	close(): void {
		if (this.#closing) return;
		this.#closing = true;
		for (const child of [...this.#children.keys()]) {
			try {
				child.close();
			} catch (error) {
				this.#rememberFailure(error);
				if (this.#children.has(child)) this.#unsafeToRelease = true;
			}
		}
		this.#ffi.close();
		void this.#ffi.waitClosed().then(
			() => {
				this.#ffiSettled = true;
				this.#finishClose();
			},
			(error) => {
				this.#rememberFailure(error);
				this.#ffiSettled = true;
				this.#finishClose();
			},
		);
		this.#finishClose();
	}

	waitClosed(): Promise<void> {
		this.close();
		return this.#closed.promise;
	}

	#rememberFailure(error: unknown): void {
		if (this.#failure === noFailure) this.#failure = error;
	}

	#finishClose(): void {
		if (this.#settled || !this.#closing) return;
		if (this.#unsafeToRelease) {
			this.#settled = true;
			this.#closed.reject(
				this.#failure === noFailure ? new Error("FFI child release failed") : this.#failure,
			);
			return;
		}
		if (!this.#ffiSettled || this.#children.size !== 0) return;
		this.#settled = true;
		if (this.#failure === noFailure) {
			this.#closed.resolve();
		} else {
			this.#closed.reject(this.#failure);
		}
	}
}
