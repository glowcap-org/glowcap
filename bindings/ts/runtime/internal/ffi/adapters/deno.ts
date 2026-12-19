// Deno FFI adapter. The shared pointer wrapper keeps native pointers opaque.

import type { FfiCallback, FfiType, Ptr, RuntimeAdapter, RuntimeFfi, SymbolDef, Symbols } from "../runtime.ts";
import { type PtrBridge, wrapCallbackFn, wrapSymbols } from "./ptr_wrap.ts";

// deno-lint-ignore no-explicit-any
const D = (globalThis as any).Deno;

// Deno's FFI type names match our vocabulary one for one.
function denoType(t: FfiType): Deno.NativeType {
	return t as Deno.NativeType;
}

function denoDef(def: SymbolDef): Deno.ForeignFunction {
	return {
		parameters: def.parameters.map(denoType),
		result: denoType(def.result),
		...(def.nonblocking ? { nonblocking: true } : {}),
	};
}

const bridge: PtrBridge<Deno.PointerValue> = {
	toPtr(p: Deno.PointerValue): Ptr {
		return p === null ? 0n : BigInt(D.UnsafePointer.value(p));
	},
	fromPtr(p: Ptr): Deno.PointerValue {
		return D.UnsafePointer.create(p);
	},
};

const ffi: RuntimeFfi = {
	offloadsBlockingCalls: () => true,
	dlopen(path: string, defs: Record<string, SymbolDef>): Symbols {
		const denoDefs: Record<string, Deno.ForeignFunction> = {};
		for (const [name, def] of Object.entries(defs)) {
			denoDefs[name] = denoDef(def);
		}
		return wrapSymbols(defs, D.dlopen(path, denoDefs).symbols, bridge);
	},

	makeCallback(
		def: SymbolDef,
		fn: (...args: unknown[]) => unknown,
	): FfiCallback {
		const cb = new D.UnsafeCallback(denoDef(def), wrapCallbackFn(def, fn, bridge));
		return {
			pointer: bridge.toPtr(cb.pointer),
			close: () => cb.close(),
		};
	},

	pointerOf(buf: Uint8Array): Ptr {
		// 0n for an empty buffer, matching the RuntimeFfi contract and the bun
		// adapter explicitly rather than relying on `UnsafePointer.of` returning
		// null for a zero-length view.
		if (buf.byteLength === 0) return 0n;
		return bridge.toPtr(D.UnsafePointer.of(buf));
	},

	readMemory(ptr: Ptr, len: number): ArrayBuffer {
		if (ptr === 0n || len === 0) return new ArrayBuffer(0);
		// One copy, straight from FFI memory into a buffer this side owns.
		// `getArrayBuffer` would hand back a live view over the FFI bytes
		// (as `writeMemory` below relies on), so a copy is what makes the
		// result safe to keep past the call that lent the pointer.
		const owned = new Uint8Array(len);
		D.UnsafePointerView.copyInto(bridge.fromPtr(ptr), owned);
		return owned.buffer;
	},

	writeMemory(ptr: Ptr, bytes: Uint8Array): void {
		if (ptr === 0n || bytes.length === 0) return;
		// getArrayBuffer here is a live view over the FFI memory, so writing
		// through it writes the pointer's bytes directly.
		const view = new D.UnsafePointerView(bridge.fromPtr(ptr));
		new Uint8Array(view.getArrayBuffer(bytes.length) as ArrayBuffer).set(bytes);
	},

	libSuffix() {
		return D.build.os === "darwin" ? "dylib" : D.build.os === "windows" ? "dll" : "so";
	},
};

export const adapter: RuntimeAdapter = { ffi };
