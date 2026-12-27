// Select the FFI adapter that loads archives and calls their symbols.
// Transport providers own networking.
//
// Deno's adapter is selected synchronously. Bun's adapter is pulled in with a
// dynamic `import()` only when `ensureRuntimeReady` is awaited, so `bun:ffi`
// stays off every other runtime's static graph. A browser injects its wasm
// adapter before importing this module. No module-level top-level await is
// used: symbol tables open lazily on their first real call.
//
// Pointers cross this seam as `bigint` addresses (`0n` is null). Deno's opaque
// `PointerValue` and Bun's numeric pointers are converted to and from `bigint`
// inside their adapters, so the layers above hold one pointer representation.

import { retainSecondaryFailure } from "../../cleanup.ts";
import { type AbiLayout, layout64, setActiveLayout } from "../layout.ts";
// Deno's adapter constructs synchronously (it touches only `Deno.*` globals,
// and only inside its methods), so it can be static-imported and selected
// without a top-level await. Bun's adapter imports `bun:ffi` and is loaded
// lazily instead, keeping that runtime-only specifier off Deno's and the
// browser bundle's static graph.
import { adapter as denoAdapter } from "./adapters/deno.ts";
import { openNoting } from "./resolution_notes.ts";

/** An FFI pointer as a `bigint` address. `0n` is the null pointer. */
export type Ptr = bigint;

/** The null pointer. */
export const NULL: Ptr = 0n;

/** The FFI type vocabulary the symbol tables use. Each adapter maps these to its
 * runtime's own FFI type names. `usize` is pointer-width; `pointer` is an opaque
 * handle passed as a `bigint`; `buffer` is a JS byte buffer whose backing memory
 * the call borrows. */
export type FfiType =
	| "void"
	| "bool"
	| "u8"
	| "u16"
	| "i32"
	| "u32"
	| "i64"
	| "u64"
	| "usize"
	| "f64"
	| "pointer"
	| "buffer";

/** A C function signature: the parameter types and the result type. `nonblocking`
 * asks the runtime to run the call off the event-loop thread and return a
 * promise (honored by Deno; the Bun adapter runs it synchronously).
 * `outBuffers` names the `buffer` parameter indexes the callee writes into:
 * the dlopen adapters ignore it (calls borrow the JS memory directly), and
 * the wasm adapter copies only those buffers back out of linear memory after
 * the call, so an input-only buffer (a fed frame chunk) never pays a
 * copy-back. Undefined means every buffer is copied back, the safe default
 * for an unannotated table. */
export interface SymbolDef {
	parameters: readonly Exclude<FfiType, "void">[];
	result: FfiType;
	nonblocking?: boolean;
	outBuffers?: readonly number[];
}

// Preserve the generated signature all the way to the caller. Only the
// adapter translates between these values and its runtime's native pointers.
type FfiValue<T> = T extends "pointer" | "usize" | "i64" | "u64" ? bigint
	: T extends "buffer" ? Uint8Array | null
	: T extends "void" ? void
	: T extends "bool" ? boolean
	: number;
type Arguments<P extends SymbolDef["parameters"]> = { -readonly [K in keyof P]: FfiValue<P[K]> };
type ResultOf<D extends SymbolDef> = FfiValue<D["result"]>;
type Archive<D extends Record<string, SymbolDef>> = {
	[K in keyof D]: (
		...args: Arguments<D[K]["parameters"]>
	) => D[K] extends { nonblocking: true } ? ResultOf<D[K]> | Promise<ResultOf<D[K]>> : ResultOf<D[K]>;
};

/** A loaded archive's callable symbols. A `pointer` parameter takes a `Ptr`
 * (`bigint`); a `buffer` parameter takes a `Uint8Array` (or `null`); a `pointer`
 * result comes back as a `Ptr`. */
// deno-lint-ignore no-explicit-any
export type Symbols = Record<string, (...args: any[]) => any>;

/** The identity a binding expects of a loaded archive. `symbol` is the function that reports the archive's fingerprint,
 * `expected` is the value this binding was generated against, and `archive` names it in errors. */
export interface ArchiveFingerprint {
	readonly symbol: string;
	readonly expected: bigint;
	readonly archive: string;
}

/** An FFI callback backed by a JS function: its address and a release. The
 * function receives `bigint` for every pointer and 64-bit argument and returns a
 * `bigint` for a pointer result (or nothing for `void`). */
export interface FfiCallback {
	readonly pointer: Ptr;
	close(): void;
}

/** The loader owns a library from open through symbol binding and verification. */
export interface LoadedLibrary {
	bind(): Symbols;
	close(): void;
}

/** The FFI seam: load an archive, mint an FFI callback, take the address of a
 * JS buffer, read and write FFI memory, and name the platform's
 * shared-library suffix. */
export interface RuntimeFfi {
	/** Whether a `SymbolDef.nonblocking` call leaves this JavaScript
	 * event-loop thread. A promise-shaped wrapper is not enough: transports use
	 * this capability before entering an FFI call that may wait on I/O. */
	offloadsBlockingCalls(): boolean;
	/** Open the library at `path`. Throw on failure or return a handle the loader
	 * can close if binding or verification fails. */
	dlopen(path: string, defs: Record<string, SymbolDef>): LoadedLibrary;
	/** An FFI callback over `fn` with signature `def`. Deno and Bun both
	 * register callbacks globally (a callback pointer is callable from any
	 * loaded archive), so one runtime-level factory serves every library. Keep
	 * the handle alive while FFI code may invoke it; `close` releases it. */
	// deno-lint-ignore no-explicit-any
	makeCallback(def: SymbolDef, fn: (...args: any[]) => any): FfiCallback;
	/** The address of `buf`'s backing memory, stable only for the synchronous
	 * window in which it is used. Concretely: valid across at most one
	 * subsequent outermost symbol call (the wasm adapter stages a copy and
	 * frees stale stagings at call entry; a caller that retries a call must
	 * re-take its pointers). `0n` for an empty buffer. */
	pointerOf(buf: Uint8Array): Ptr;
	/** A freshly-owned copy of `len` bytes at `ptr`. Empty for a null pointer or
	 * zero length. */
	readMemory(ptr: Ptr, len: number): ArrayBuffer;
	/** Write `bytes` into FFI memory at `ptr` (the inverse of `readMemory`),
	 * for filling a C out-parameter a callback is handed by pointer. No-op for a
	 * null pointer. */
	writeMemory(ptr: Ptr, bytes: Uint8Array): void;
	/** The platform's shared-library suffix: `so`, `dylib`, or `dll`. */
	libSuffix(): "so" | "dylib" | "dll";
}

/** Runtime FFI and optional target-specific ABI layout. */
export interface RuntimeAdapter {
	ffi: RuntimeFfi;
	layout?: AbiLayout;
}

// The two runtime globals this binding probes for. Bun and Deno each expose a
// namesake global; anything else is unsupported and fails loud.
const bun: unknown = Reflect.get(globalThis, "Bun");
const hasDenoFfi = typeof Deno !== "undefined" && typeof Deno.dlopen === "function";

/** The detected host runtime. */
export type RuntimeName = "deno" | "bun";

function detectRuntime(): RuntimeName {
	if (typeof bun !== "undefined") return "bun";
	if (hasDenoFfi) return "deno";
	throw new Error("unsupported runtime (Deno and Bun are supported)");
}

/** The browser installs its Wasm adapter under this key before it imports
 * `@glowcap/runtime`. An injected adapter bypasses native runtime detection. */
export const injected_adapter_key = Symbol.for("glowcap.runtime.adapter");

/** The adapter the browser installed, or undefined. */
export function injectedAdapter(): RuntimeAdapter | undefined {
	return Reflect.get(globalThis, injected_adapter_key);
}

/** The active adapter, resolved without a top-level await. An injected
 * adapter (the wasm browser binding) and Deno resolve here synchronously; Bun
 * is undefined until `ensureRuntimeReady` loads it. Keeping this module free
 * of top-level await is what lets a browser bundle it into one file: esbuild
 * flattens every module's top-level await, and the runtime's import graph
 * deadlocks around one. */
function resolveSync(): RuntimeAdapter | undefined {
	const injected = injectedAdapter();
	if (injected !== undefined) return injected;
	if (typeof bun === "undefined" && hasDenoFfi) return denoAdapter;
	return undefined;
}

let selected: RuntimeAdapter | undefined = resolveSync();
if (selected) setActiveLayout(selected.layout ?? layout64);

// True once the active adapter has been used for real work (`active()` handed
// it to an FFI op). Before this, an explicit injection may still
// override an auto-resolved adapter; after it, the adapter is committed and can
// never be swapped, because a cached symbol table would point at the wrong
// runtime.
let committed = false;

let readying: Promise<RuntimeAdapter> | undefined;

// Adopt an adapter injected after this module loaded. The browser binding sets
// its global then imports the runtime, but a static import chain may have
// evaluated this module first, so the injection can land after `resolveSync`
// already picked the host's own adapter. An explicit injection (the wasm
// browser binding, ADR-0034) is authoritative: it overrides an adapter
// auto-resolved from the host runtime, so a Deno or Bun process that
// instantiates a wasm peer (a browser peer under test, or a relay harness)
// runs on the injected adapter instead of its own FFI. The override is
// safe only before the auto-resolved adapter is committed to real work; after
// that its symbol tables are live, so a committed adapter is never swapped.
// Both the synchronous `active()` and the async `ensureRuntimeReady()` resolve
// through here. Idempotent once the injected adapter is the selected one.
function adoptInjectedAdapter(): void {
	const injected = injectedAdapter();
	if (injected === undefined || selected === injected) return;
	if (selected !== undefined && committed) return;
	selected = injected;
	setActiveLayout(selected.layout ?? layout64);
}

/** Ensure the FFI runtime is resolved. Deno and the injected browser adapter
 * are ready synchronously at import; Bun loads its adapter here (its `bun:ffi`
 * import is off the static graph). Await this before the first FFI
 * use on Bun; the async public entry points (`connect`, `listen`, a `Server`'s
 * accept) already do. Idempotent. */
export function ensureRuntimeReady(): Promise<RuntimeAdapter> {
	// A browser adapter injected after this module loaded resolves here too: the
	// async `connect`/`listen` path awaits this before its first dial, so without
	// this check it would fall through to `detectRuntime()` and wrongly reject the
	// injected wasm adapter as an unsupported runtime.
	adoptInjectedAdapter();
	if (selected) return Promise.resolve(selected);
	readying ??= (async () => {
		const adapter = detectRuntime() === "deno"
			? (await import("./adapters/deno.ts")).adapter
			: (await import("./adapters/bun.ts")).adapter;
		selected = adapter;
		setActiveLayout(adapter.layout ?? layout64);
		return adapter;
	})();
	return readying;
}

function active(): RuntimeAdapter {
	adoptInjectedAdapter();
	if (!selected) {
		throw new Error(
			"glowcap: FFI runtime not ready — await ensureRuntimeReady() before " +
				"the first FFI use (Bun); Deno and the browser resolve synchronously",
		);
	}
	// The adapter is handed to a real FFI op; lock it so a later
	// injection cannot swap a runtime whose symbol tables are already live.
	committed = true;
	return selected;
}

/** The host runtime's FFI seam. Delegates to the active adapter so this module
 * needs no top-level await; the adapter is resolved by the time any real call
 * lands (synchronously on Deno and the browser, after `ensureRuntimeReady` on
 * Bun). */
export const ffi: RuntimeFfi = {
	offloadsBlockingCalls: () => active().ffi.offloadsBlockingCalls(),
	dlopen: (path, defs) => openNoting(path, () => active().ffi.dlopen(path, defs)),
	makeCallback: (def, fn) => active().ffi.makeCallback(def, fn),
	pointerOf: (buf) => active().ffi.pointerOf(buf),
	readMemory: (ptr, len) => active().ffi.readMemory(ptr, len),
	writeMemory: (ptr, bytes) => active().ffi.writeMemory(ptr, bytes),
	libSuffix: () => active().ffi.libSuffix(),
};

/** Throw when `symbols` lacks the fingerprint reader `contract` names, or when it reports a fingerprint other than the
 * one this binding was generated against. */
export function requireArchiveFingerprint(
	symbols: Readonly<Record<string, unknown>>,
	contract: ArchiveFingerprint,
): void {
	const read = symbols[contract.symbol];
	if (typeof read !== "function") {
		throw new Error(
			`${contract.archive}: missing archive fingerprint (${contract.symbol}); rebuild the FFI libraries from this checkout`,
		);
	}
	// The wasm boundary hands i64 back signed; normalize both sides to the
	// unsigned word the generator emits, so a high-bit fingerprint compares
	// and prints identically on every adapter.
	const actual = BigInt.asUintN(64, BigInt(read()));
	const expected = BigInt.asUintN(64, contract.expected);
	if (actual !== expected) {
		throw new Error(
			`${contract.archive}: callable surface does not match this binding ` +
				`(expected ${expected.toString(16)}, got ${actual.toString(16)}); rebuild the FFI libraries`,
		);
	}
}

function loadOnce(open: () => LoadedLibrary, contract?: ArchiveFingerprint): () => Symbols {
	let opened: Symbols | undefined;
	return () => {
		if (opened) return opened;
		const library = open();
		try {
			const symbols = library.bind();
			if (contract) requireArchiveFingerprint(symbols, contract);
			return opened = symbols;
		} catch (primary) {
			try {
				library.close();
			} catch (secondary) {
				retainSecondaryFailure(primary, secondary);
			}
			throw primary;
		}
	};
}

/** POSIX descriptor calls use the system library, which has no Glowcap ABI. */
export function libcLoader<const D extends Record<string, SymbolDef>>(defs: D): () => Archive<D>;
export function libcLoader(defs: Record<string, SymbolDef>): () => Symbols {
	return loadOnce(() => ffi.dlopen(ffi.libSuffix() === "dylib" ? "libSystem.B.dylib" : "libc.so.6", defs));
}

/** Open once on demand. A failed fingerprint check must leave no cached calls. */
export function archiveLoader<const D extends Record<string, SymbolDef>>(
	pathFn: () => string,
	defs: D,
	contract: ArchiveFingerprint & { symbol: keyof D },
): () => Archive<D>;
export function archiveLoader(
	pathFn: () => string,
	defs: Record<string, SymbolDef>,
	contract: ArchiveFingerprint,
): () => Symbols {
	return loadOnce(() => ffi.dlopen(pathFn(), defs), contract);
}

/** A lazily-opened archive: the library is `dlopen`ed on first symbol access,
 * not at module load, so a symbol table can be declared before the runtime is
 * ready (Bun) and a browser bundle carries no eager `dlopen` at import time.
 * `pathFn` is resolved on first open too (it reads `ffi.libSuffix()`, which
 * needs the runtime ready). Deno and the browser open on the first real call,
 * which is already past import. */
export function lazySymbols<const D extends Record<string, SymbolDef>>(
	pathFn: () => string,
	defs: D,
	contract: ArchiveFingerprint & { symbol: keyof D },
): Archive<D>;
export function lazySymbols(
	pathFn: () => string,
	defs: Record<string, SymbolDef>,
	contract: ArchiveFingerprint,
): Symbols {
	const open = archiveLoader(pathFn, defs, contract);
	const unopened: Symbols = {};
	return new Proxy(unopened, {
		get: (_t, prop) => Reflect.get(open(), prop),
		has: (_t, prop) => prop in open(),
	});
}
