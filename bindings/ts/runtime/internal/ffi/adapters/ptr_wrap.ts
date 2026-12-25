// Internal: the pointer-marshalling spine the runtime adapters share.
//
// Deno and Bun each model an FFI pointer their own way (Deno an opaque
// `PointerValue`, Bun a JavaScript number) while the seam above speaks only
// `bigint`. Both adapters apply the identical plan: convert the
// pointer-typed parameters and result at each call, and leave a pointer-free
// signature untouched. The plan lives here once, parameterized by the
// adapter's own `toPtr`/`fromPtr` pair. Each adapter keeps only what is
// runtime-specific: its FFI type map, its dlopen/callback
// constructors, its memory and socket primitives.

import type { Ptr, SymbolDef, Symbols } from "../runtime.ts";

/** An adapter's pointer bridge: its FFI pointer representation to and from
 * the seam's `bigint`. */
export interface PtrBridge<NP> {
	toPtr(p: NP): Ptr;
	fromPtr(p: Ptr): NP;
}

// The marshalling plan for one signature: which parameter positions carry a
// pointer, and whether the result does.
function ptrPlan(def: SymbolDef): { params: number[]; result: boolean } {
	const params: number[] = [];
	def.parameters.forEach((t, i) => {
		if (t === "pointer") params.push(i);
	});
	return { params, result: def.result === "pointer" };
}

// A nonblocking call hands the runtime the address of each buffer and returns
// while the callee, on another thread, can still read or write through it. The
// runtime keeps no reference of its own, so a buffer the caller built inline
// is unreachable from that moment and the collector may free its memory under
// the callee. Every argument list of a call in flight is held here until the
// call settles.
const inFlight = new Set<unknown[]>();

function holdUntilSettled<T>(args: unknown[], call: Promise<T>): Promise<T> {
	inFlight.add(args);
	return call.finally(() => inFlight.delete(args));
}

/** Wrap a dlopen'd symbol table so pointer parameters and results cross the
 * seam as `bigint`, and so a nonblocking call keeps its buffers alive until it
 * settles. Any other symbol passes through unwrapped. */
export function wrapSymbols<NP>(
	defs: Record<string, SymbolDef>,
	// deno-lint-ignore no-explicit-any
	raw: Record<string, (...args: any[]) => any>,
	bridge: PtrBridge<NP>,
): Symbols {
	const out: Symbols = {};
	for (const [name, def] of Object.entries(defs)) {
		const fn = raw[name];
		const { params, result } = ptrPlan(def);
		const holds = def.nonblocking === true && def.parameters.includes("buffer");
		if (params.length === 0 && !result && !holds) {
			out[name] = fn;
			continue;
		}
		// deno-lint-ignore no-explicit-any
		out[name] = (...args: any[]) => {
			for (const i of params) args[i] = bridge.fromPtr(args[i]);
			const r = fn(...args);
			// A runtime that runs the call inline returns its value, not a promise.
			if (holds && r instanceof Promise) return holdUntilSettled(args, r);
			return result ? bridge.toPtr(r) : r;
		};
	}
	return out;
}

/** Wrap a callback body so pointer arguments arrive as `bigint` and a pointer
 *  result returns as the runtime's FFI pointer. This is the mirror image of
 * `wrapSymbols`, for the JS function an FFI callback invokes. */
export function wrapCallbackFn<NP>(
	def: SymbolDef,
	// deno-lint-ignore no-explicit-any
	fn: (...args: any[]) => any,
	bridge: PtrBridge<NP>,
	// deno-lint-ignore no-explicit-any
): (...args: any[]) => any {
	const { params, result } = ptrPlan(def);
	// deno-lint-ignore no-explicit-any
	return (...args: any[]) => {
		for (const i of params) args[i] = bridge.toPtr(args[i]);
		const r = fn(...args);
		return result ? bridge.fromPtr(r) : r;
	};
}
