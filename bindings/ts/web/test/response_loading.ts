// Browser-loading contract, exercised by web-peer-test with the built Host.
// HTTP failures must precede compilation; generic static-server MIME types
// still load, while a malformed streamed module keeps its original failure.
import { init, type WasmSource } from "@glowcap/web";
import { fail } from "../../test/assert.ts";
import type { Runtime } from "@glowcap/runtime";
import { INVALID_ARGUMENT } from "@glowcap/abi";

/** A C refusal must cross the Wasm out-buffer seam without replacing its error. */
export async function proveHostFailure(runtime: Runtime): Promise<void> {
	const { GlowcapError } = await import("@glowcap/runtime");
	try {
		await runtime.host.enliven("not a sturdyref");
	} catch (error) {
		if (!(error instanceof GlowcapError) || error.code !== INVALID_ARGUMENT || !error.detail) {
			fail(`Wasm Host refusal lost its code or diagnostic: ${String(error)}`);
		}
		return;
	}
	fail("malformed sturdyref unexpectedly reached an enliven result");
}

async function rejection(source: WasmSource, seed = new Uint8Array(1)): Promise<unknown> {
	try {
		await init({ wasm: source, seed });
	} catch (error) {
		return error;
	}
	fail("invalid browser runtime input unexpectedly initialized");
}

export async function proveResponseLoading(wasmBytes: Uint8Array<ArrayBuffer>): Promise<void> {
	// A valid empty Wasm module has no Host ABI.
	const bytes = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]).buffer;
	// Like a buffer from a different window, this has the right internal
	// slots but does not inherit this window's ArrayBuffer.prototype.
	Object.setPrototypeOf(bytes, null);
	const empty = await rejection(bytes);
	if (!(empty instanceof Error) || !empty.message.includes("missing Wasm memory")) {
		fail("the loader did not identify a missing Host memory");
	}

	const missing = new Response("not found", { status: 404, statusText: "Not Found" });
	Object.defineProperty(missing, "url", { value: "https://example.invalid/glowcap_host.wasm" });
	const httpError = await rejection(Promise.resolve(missing));
	if (
		!(httpError instanceof Error) ||
		!httpError.message.includes("HTTP 404 Not Found") ||
		!httpError.message.includes(missing.url)
	) {
		fail(`Wasm HTTP failure lost its status or URL: ${String(httpError)}`);
	}
	if (missing.bodyUsed) fail("Wasm HTTP failure consumed its response body");

	const malformed = new Response("invalid Wasm", { headers: { "content-type": "application/wasm" } });
	let bufferedReads = 0;
	const readBytes = malformed.arrayBuffer.bind(malformed);
	malformed.arrayBuffer = () => {
		bufferedReads += 1;
		return readBytes();
	};
	const compileError = await rejection(malformed);
	if (!(compileError instanceof WebAssembly.CompileError)) {
		fail(`malformed Wasm lost its compilation failure: ${String(compileError)}`);
	}
	if (typeof WebAssembly.instantiateStreaming === "function" && bufferedReads !== 0) {
		fail("malformed streamed Wasm retried through a buffered read");
	}

	// Model an older build with the same layout and an outdated Host export.
	// Rename the exported symbol in place to preserve the Wasm section sizes.
	const stale = wasmBytes.slice();
	const fingerprint = new TextEncoder().encode("glowcap_host_archive_fingerprint");
	const offset = stale.findIndex((byte, i) =>
		byte === fingerprint[0] && fingerprint.every((b, j) => stale[i + j] === b)
	);
	if (offset < 0) fail("could not find the Host fingerprint export in the Wasm fixture");
	stale[offset] = "x".charCodeAt(0);
	const staleError = await rejection(stale, new Uint8Array(32));
	if (!(staleError instanceof Error) || !staleError.message.includes("glowcap_host_archive_fingerprint")) {
		fail(`stale Wasm did not report the missing fingerprint: ${String(staleError)}`);
	}

	// A second bundle can install its adapter while this one awaits Wasm.
	const key = Symbol.for("glowcap.runtime.adapter");
	const other = {};
	const opening = rejection(wasmBytes);
	Reflect.set(globalThis, key, other);
	try {
		const error = await opening;
		if (
			!(error instanceof Error) || !error.message.includes("adapter is already installed") ||
			Reflect.get(globalThis, key) !== other
		) {
			fail("a delayed WebAssembly load displaced another adapter");
		}
	} finally {
		Reflect.deleteProperty(globalThis, key);
	}

	// Each valid source must reach Host construction, where the invalid seed
	// refuses it. That leaves the one-page adapter slot available to the next
	// source and proves the same recovery path as the final successful init.
	for (
		const source of [
			wasmBytes,
			new Response(wasmBytes, { headers: { "content-type": "application/wasm" } }),
			new Response(wasmBytes),
		]
	) {
		const seedError = await rejection(source);
		if (!(seedError instanceof Error) || !seedError.message.includes("seed must be 32 bytes")) {
			fail(`valid Wasm response did not reach Host construction: ${String(seedError)}`);
		}
	}
}
