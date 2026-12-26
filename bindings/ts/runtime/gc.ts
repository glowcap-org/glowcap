// Distributed GC (ADR-0025), opt-in and off by default. Owns the Host-wide
// `HostGc` state, recursive application-value tracking / verb-head `drainGc`, and
// FFI release verbs. Session and RemotePromise select tracking for native
// outcomes. Rejected fetch values and other unexposed outcomes retire through
// the release queue directly. Public
// vow lifetime is mandatory and uses the same Host-owned scheduler.

import { StagingAllocationError } from "./adapter.ts";
import { hostS } from "./internal/ffi/host.ts";
import type { Ptr } from "./internal/ffi/runtime.ts";
import { INTERNAL, OK, releaseResultCode, releaseResultConsumed, WOULD_BLOCK } from "@glowcap/abi";
import { hostError, retainSecondaryFailure } from "./errors.ts";
import { parkedReferenceSlot, readArgArray, refStruct } from "./abi_value.ts";
import { ab } from "./internal/seam.ts";
import { type Argument, isReference, PSet, PStruct, Ref, refFromId, setRefReleased, Tagged } from "./value.ts";

/** Host callbacks HostGc needs without importing Host. */
export interface GcHandle {
	readonly released: boolean;
	readonly hostRaw: Ptr;
	/** Whether a behavior is running, when the Host refuses a vow's release. */
	readonly insideTurn: boolean;
	kick(): void;
	/** Record a release that failed for good, which has no caller. */
	recordRelease(failure: unknown): void;
	/** Drain again later: a refused release still waits in its queue. */
	releaseKept(): void;
	abandonVow(vow: bigint): void;
	/** Park a drain on the event loop (finalizer path must not call host FFI). */
	scheduleDrain(run: () => void): void;
}

/** A deferred answer to break, with the reason its caller sees. */
interface ResolverBreak {
	readonly resolver: bigint;
	readonly reason: Uint8Array;
}

/** Host-wide GC state. A projected Ref may be homed on a sibling session, and it
 * may outlive the session through which it arrived, so neither the finalizer
 * registry nor its release queue may belong to a Session. */
export class HostGc {
	#registry: FinalizationRegistry<bigint> | null = null;
	#vowRegistry: FinalizationRegistry<bigint> | null = null;
	readonly pending: bigint[] = [];
	readonly pendingVows: bigint[] = [];
	readonly #pendingBreaks: ResolverBreak[] = [];
	readonly #pendingVowIds = new Set<bigint>();
	#h: GcHandle | null = null;
	#scheduled = false;
	#draining = false;

	/** Bind the live Host once so track/drain can schedule progress. */
	bind(h: GcHandle): void {
		this.#h = h;
	}

	/** Retire queues whose FFI Host owner has been consumed. */
	retire(): void {
		this.#h = null;
		this.#scheduled = false;
		this.pending.length = 0;
		this.pendingVows.length = 0;
		this.#pendingBreaks.length = 0;
		this.#pendingVowIds.clear();
	}

	/** Register one projected capability occurrence selected for collection.
	 * Each registration owns its existing C retain until the wrapper becomes
	 * unreachable or explicit release disarms it. The first registration creates
	 * one Host-wide FinalizationRegistry. No payload or C retain is copied.
	 * The id is an opaque Host-scoped identity (ADR-0026).
	 * Tracking is scoped by the application projection seam, never by an id-range branch,
	 * and the host resolves it
	 * to its home connection and real wire import when the release fires. The
	 * finalizer captures only the bare id bigint, never the `Ref`, so it
	 * cannot resurrect the handle whose death it waits on. */
	trackRef(ref: Ref): Ref {
		const h = this.#h;
		if (h === null) return ref;
		if (this.#registry === null) {
			this.#registry = new FinalizationRegistry<bigint>((token) => {
				this.#parkRef(token);
			});
		}
		this.#registry.unregister(ref);
		this.#registry.register(ref, ref.id, ref);
		return ref;
	}

	/** Adopt an explicit C retain, with mandatory cleanup even when Session GC is off. */
	adoptRef(id: bigint): Ref {
		let ref: Ref | undefined;
		try {
			ref = refFromId(id);
			return this.trackRef(ref);
		} catch (failure) {
			if (ref !== undefined) this.disarm(ref);
			try {
				this.#parkRef(id);
			} catch (cleanup) {
				retainSecondaryFailure(failure, cleanup);
			}
			throw failure;
		}
	}

	/** C hands over the entire argument tree at once. If registration fails,
	 * finish the copy so discard can return even the unvisited suffix. */
	readTurnArguments(ptr: Ptr, count: bigint): Argument[] {
		let failure: { error: unknown } | undefined;
		const args = readArgArray(ptr, count, (ref) => {
			if (failure) return;
			try {
				this.trackRef(ref);
			} catch (error) {
				failure = { error };
			}
		});
		if (failure) {
			this.discardArgument(args);
			throw failure.error;
		}
		return args;
	}

	/** Attach one finalizer unit to every capability occurrence in a value the
	 * FFI Host has just projected. Containers stay intact; equal ids in two
	 * leaves remain two guards because FFI projection minted two retains. */
	trackArgument(value: Argument): Argument {
		this.#visitArgument(value, false);
		return value;
	}

	/** Retire an unexposed native outcome without waiting for wrapper collection.
	 * Disarming prior tracking transfers each occurrence to the existing release
	 * queue. The caller must relinquish the value before this schedules progress. */
	discardArgument(value: Argument): void {
		const h = this.#h;
		if (h === null) return;
		this.#visitArgument(value, true);
		if (this.pending.length !== 0) {
			try {
				this.#schedule(h);
			} catch (failure) {
				h.recordRelease(failure);
			}
		}
	}

	#visitArgument(value: Argument, discard: boolean): void {
		if (isReference(value)) {
			if (discard) {
				this.disarm(value);
				this.pending.push(value.id);
			} else this.trackRef(value);
			return;
		}
		if (Array.isArray(value)) {
			for (const item of value) this.#visitArgument(item, discard);
		} else if (value instanceof PSet) {
			for (const item of value.items) this.#visitArgument(item, discard);
		} else if (value instanceof Tagged) {
			for (const item of value.value) this.#visitArgument(item, discard);
		} else if (value instanceof PStruct) {
			for (const [, item] of value.entries) this.#visitArgument(item, discard);
		}
	}

	releaseRef(hostRaw: Ptr, ref: Ref): number {
		const bytes = ab(refStruct(ref));
		// A committed release can run a callback before returning.
		setRefReleased(ref, true);
		let rc;
		try {
			rc = hostS.glowcap_host_ref_release(hostRaw, bytes, 1n);
		} catch (error) {
			if (error instanceof StagingAllocationError) setRefReleased(ref, false);
			throw error;
		}
		if (releaseResultConsumed(rc)) this.disarm(ref);
		else setRefReleased(ref, false);
		return rc;
	}

	disarm(ref: Ref): void {
		this.#registry?.unregister(ref);
	}

	/** Bind one FFI Host vow to its public promise wrapper. */
	trackVow(handle: object, vow: bigint): void {
		const h = this.#h;
		if (h === null) return;
		if (this.#vowRegistry === null) {
			this.#vowRegistry = new FinalizationRegistry<bigint>((token) => {
				this.parkVow(token);
			});
		}
		this.#vowRegistry.register(handle, vow);
	}

	/** Drain parked GC releases: one release delta per reclaimed token, then
	 * a kick so the op:gc-exports flushes. Vows and deferred answers wait for a
	 * running behavior to return. */
	drainGc(): void {
		const h = this.#h;
		if (h === null || h.released || this.#draining) return;
		if (this.pending.length === 0 && this.pendingVows.length === 0 && this.#pendingBreaks.length === 0) return;

		let kept = false;
		let released = false;
		// A callback may append more work. Compact only the starting prefix,
		// preserving refused releases and any unattempted suffix on a throw.
		const drain = <T>(queue: T[], release: (entry: T) => number, ids?: Set<T>) => {
			const count = queue.length;
			let read = 0;
			let write = 0;
			try {
				while (read < count && this.#h === h) {
					const entry = queue[read];
					const rc = release(entry);
					if (this.#h !== h) return;
					read++;
					if (isKept(rc)) {
						queue[write++] = entry;
						kept = true;
						continue;
					}
					released = true;
					ids?.delete(entry);
					if (rc !== OK) h.recordRelease(hostError(releaseResultCode(rc)));
				}
			} catch (error) {
				// Staging failed before the native call. Keep this occurrence
				// and the untouched suffix for the Host's memory retry.
				if (!(error instanceof StagingAllocationError)) throw error;
				kept = true;
			} finally {
				if (this.#h === h) {
					if (read < queue.length) queue.copyWithin(write, read);
					queue.length -= read - write;
				}
			}
		};

		this.#draining = true;
		try {
			if (this.pending.length) {
				const slot = parkedReferenceSlot();
				drain(this.pending, (token) => hostS.glowcap_host_ref_release(h.hostRaw, slot(token), 1n));
			}
			if (h.insideTurn) return;
			if (this.pendingVows.length) {
				drain(this.pendingVows, (vow) => {
					h.abandonVow(vow);
					return hostS.glowcap_host_vow_release(h.hostRaw, vow);
				}, this.#pendingVowIds);
			}
			if (this.#pendingBreaks.length) {
				drain(
					this.#pendingBreaks,
					({ resolver, reason }) =>
						hostS.glowcap_host_resolver_abandon(h.hostRaw, resolver, ab(reason), BigInt(reason.length)),
				);
			}
		} finally {
			this.#draining = false;
			if (this.#h === h) {
				if (kept) h.releaseKept();
				if (released) h.kick();
			}
		}
	}

	/** Transfer one callerless vow release to the Host owner loop. */
	parkVow(vow: bigint): void {
		const h = this.#h;
		if (h === null) return;
		if (!this.#pendingVowIds.has(vow)) {
			this.#pendingVowIds.add(vow);
			this.pendingVows.push(vow);
		}
		this.#schedule(h);
	}

	/** Break a deferred answer whose behavior failed, by the same rule. */
	breakResolver(resolver: bigint, reason: string): void {
		this.#pendingBreaks.push({ resolver, reason: new TextEncoder().encode(reason) });
		this.drainGc();
	}

	#parkRef(token: bigint): void {
		const h = this.#h;
		if (h === null) return;
		this.pending.push(token);
		this.#schedule(h);
	}

	#schedule(h: GcHandle): void {
		if (this.#scheduled) return;
		this.#scheduled = true;
		try {
			h.scheduleDrain(() => {
				this.#scheduled = false;
				this.#drainScheduled();
			});
		} catch (failure) {
			this.#scheduled = false;
			throw failure;
		}
	}

	#drainScheduled(): void {
		try {
			this.drainGc();
		} catch (failure) {
			this.#h?.recordRelease(failure);
		}
	}
}

/** Whether a refused release made nothing and can still succeed. */
function isKept(rc: number): boolean {
	return rc === INTERNAL || rc === WOULD_BLOCK;
}
