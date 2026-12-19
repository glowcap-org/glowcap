// Bundlers discover the Bun adapter and Iroh readiness socket even when
// a browser uses the injected Wasm adapter. Neither path runs in a page.

const unavailable = (): never => {
	throw new Error("glowcap web: an FFI adapter is not available in the browser");
};

// node:net (Iroh readiness)
export class Socket {}

// bun:ffi (the bun FFI adapter)
export const dlopen = unavailable;
export const FFIType: Record<string, number> = {};
export class JSCallback {}
export const ptr = unavailable;
export const toArrayBuffer = unavailable;
