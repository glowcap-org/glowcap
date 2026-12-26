import type { Ptr } from "./internal/ffi/runtime.ts";
import type { Argument, Behavior } from "./value.ts";

/** What a turn asks of the Host whose behavior it runs. The turn supplies the
 * ingress session, and the Host maps that borrowed handle onto the binding's
 * public wrapper. */
export interface TurnHostOwner {
	turnSession(ptr: Ptr): object | null;
	trackTurnArguments(session: object | null, args: Argument[]): void;
	deferTurnToPromise(turn: Ptr, pending: PromiseLike<Argument | void>): boolean;
	refuseTellAtCap(turn: Ptr, args: Argument[]): Error | null;
}

/** One hosted object's behavior and Host-local reference resolver. */
export interface BehaviorEntry {
	run: Behavior;
	/** The Host this behavior belongs to. Most Host verbs run whatever work is
	 * queued before they return, so a turn takes its Host from here and not from
	 * the verb that ran it. */
	readonly host: TurnHostOwner;
	/** Resolve a local Host capability id to its entry, or null before the entry
	 * joins the Host's local-composition index. */
	resolveLocal: ((refId: bigint) => BehaviorEntry | undefined) | null;
	/** The Host capability a session spawn indexed this entry under, so the
	 * library's free callback retires that row with the entry. */
	hostedId?: bigint;
}

// A live Host strongly owns its entries; the process-wide index stays weak so
// behavior closures cannot turn Host-local cycles into global roots.
const registry = new Map<bigint, WeakRef<BehaviorEntry>>();
const ffiOwners = new Map<bigint, WeakRef<FfiBehaviorOwner>>();
let nextId = 1n;

/** Owner notified when an FFI hosted actor drops its last root. */
export interface FfiBehaviorOwner {
	ffiBehaviorReleased(id: bigint): void;
}

/** Register a hosted object's behavior, returning its pointer-sized ctx id. */
export function registerBehavior(entry: BehaviorEntry, ffiOwner?: FfiBehaviorOwner): bigint {
	const id = nextId++;
	registry.set(id, new WeakRef(entry));
	if (ffiOwner !== undefined) ffiOwners.set(id, new WeakRef(ffiOwner));
	return id;
}

/** Drop a hosted entry after its Host is released. Binding-internal. */
export function unregisterBehavior(id: bigint): void {
	ffiOwners.delete(id);
	registry.delete(id);
}

/** The entry behind a ctx id, for in-process `Forward` composition. */
export function entryFor(id: bigint): BehaviorEntry | undefined {
	const entry = registry.get(id)?.deref();
	if (entry === undefined) registry.delete(id);
	return entry;
}

/** Retire an FFI-owned publication at its last-root notification. */
export function releaseFfiBehavior(id: bigint): void {
	ffiOwners.get(id)?.deref()?.ffiBehaviorReleased(id);
	unregisterBehavior(id);
}
