// Deno FFI adapter. The shared pointer wrapper keeps native pointers opaque.

import type { FfiCallback, Ptr, RuntimeAdapter, RuntimeFfi, SymbolDef } from "../runtime.ts";
import { type PtrBridge, wrapCallbackFn, wrapSymbols } from "./ptr_wrap.ts";

// Every runtime loads this module, so the `Deno` global is read only inside
// the functions a Deno process calls. Its FFI type names match our vocabulary
// one for one.
function denoDef(def: SymbolDef): Deno.ForeignFunction {
	return {
		parameters: def.parameters,
		result: def.result,
		...(def.nonblocking ? { nonblocking: true } : {}),
	};
}

const bridge: PtrBridge<Deno.PointerValue> = {
	toPtr(p: Deno.PointerValue): Ptr {
		return p === null ? 0n : BigInt(Deno.UnsafePointer.value(p));
	},
	fromPtr(p: Ptr): Deno.PointerValue {
		return Deno.UnsafePointer.create(p);
	},
};

const ffi: RuntimeFfi = {
	offloadsBlockingCalls: () => true,
	dlopen(path: string, defs: Record<string, SymbolDef>) {
		const denoDefs: Record<string, Deno.ForeignFunction> = {};
		for (const [name, def] of Object.entries(defs)) {
			denoDefs[name] = denoDef(def);
		}
		const library = Deno.dlopen(path, denoDefs);
		return { bind: () => wrapSymbols(defs, library.symbols, bridge), close: () => library.close() };
	},

	makeCallback(
		def: SymbolDef,
		fn: (...args: unknown[]) => unknown,
	): FfiCallback {
		const cb = new Deno.UnsafeCallback(denoDef(def), wrapCallbackFn(def, fn, bridge));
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
		return bridge.toPtr(Deno.UnsafePointer.of(buf));
	},

	readMemory(ptr: Ptr, len: number): ArrayBuffer {
		const source = bridge.fromPtr(ptr);
		if (source === null || len === 0) return new ArrayBuffer(0);
		// One copy, straight from FFI memory into a buffer this side owns.
		// `getArrayBuffer` would hand back a live view over the FFI bytes
		// (as `writeMemory` below relies on), so a copy is what makes the
		// result safe to keep past the call that lent the pointer.
		const owned = new Uint8Array(len);
		Deno.UnsafePointerView.copyInto(source, owned);
		return owned.buffer;
	},

	writeMemory(ptr: Ptr, bytes: Uint8Array): void {
		const target = bridge.fromPtr(ptr);
		if (target === null || bytes.length === 0) return;
		// getArrayBuffer here is a live view over the FFI memory, so writing
		// through it writes the pointer's bytes directly.
		const view = new Deno.UnsafePointerView(target);
		new Uint8Array(view.getArrayBuffer(bytes.length)).set(bytes);
	},

	libSuffix() {
		return Deno.build.os === "darwin" ? "dylib" : Deno.build.os === "windows" ? "dll" : "so";
	},
};

export const adapter: RuntimeAdapter = { ffi };
