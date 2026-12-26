// The layer-zero proof for the browser binding (ADR-0034): the byte-fed CapTP
// Host,
// compiled to freestanding wasm32 (`zig build wasm-host`), holds a real keyed
// OCapN handshake driven entirely from JavaScript across the WASM/JS boundary.
//
// Two independent Hosts with distinct Ed25519 identities live in one wasm
// instance. One dials, one accepts, and their op:start-session frames shuttle
// between them over an in-memory byte pipe with no socket, no transport, no bridge.
// The proof is that both sessions reach `session_open`, then a wrong-peer
// sturdyref is refused before any frame is emitted. The signed handshake,
// keyed crypto, Syrup framing, entropy seam, URI parsing, and peer check all
// run inside the wasm sandbox. It mirrors the FFI
// `test/driver/core_host/` "two hosts complete the keyed handshake over
// fed bytes" scenario, one layer out through the wasm exports.
//
// The full binding lives one directory up: `mod.ts` / `adapter.ts` grow the
// same linear-memory marshalling into the runtime's wasm adapter, proved end
// to end (WebSocket, keyed handshake, both call directions) by
// `zig build web-peer-test`.

// Target-independent ABI values come straight from the generated, staleness-
// gated mirror (`gen-ts-abi-check`), so this proof cannot drift from the C ABI.
import {
	CAPTP_V1_0,
	CODEC_SYRUP,
	DEFAULT_FRAME_CAP,
	DESIGNATOR_SCHEME_ADDRESS,
	FEATURE_FULL,
	HINTS_BOOLEAN_FALSE,
	HOST_OUTBOUND_PREFIX_CAP,
	INVALID_ARGUMENT,
	LOCATOR_VIEW_ABI_VERSION,
	OK,
	WOULD_BLOCK,
} from "@glowcap/abi";
import { hostExports, requireFunctions } from "../host_exports.ts";
import { layoutFromWasmDescriptor } from "../../runtime/internal/layout.ts";

// The `GlowcapManagedFrame` byte offsets ARE target-specific (wasm32 pointers
// and usize are four bytes), so they cannot come from the 64-bit `abi.ts`. The
// wasm module reports its own layout instead, reflected at the wasm32 target it
// was compiled for, so a struct change regenerates these rather than silently
// invalidating a hand-copied constant. Read once, after instantiation.

const wasmPath = new URL("../../../../zig-out/wasm/glowcap_host.wasm", import.meta.url);

type HandshakeFunctions = {
	glowcap_host_new: (
		seed: number,
		seedLen: number,
		frameCap: number,
		verifyPartner: number,
		codec: number,
		captpVersion: number,
		features: number,
		localTurnBudget: number,
		releaseOnDrop: number,
		outHost: number,
	) => number;
	glowcap_host_release: (host: number) => number;
	glowcap_host_sealed_designator_from_seed: (
		seed: number,
		seedLen: number,
		out: number,
		outLen: number,
	) => number;
	glowcap_host_session_open_dialed_locator: (
		host: number,
		locator: number,
		outSession: number,
	) => number;
	glowcap_host_session_open_accepted: (
		host: number,
		transport: number,
		transportLen: number,
		designatorScheme: number,
		serverDesignator: number,
		serverDesignatorLen: number,
		acceptedLocalAddr: number,
		acceptedLocalAddrLen: number,
		outSession: number,
	) => number;
	glowcap_host_session_release: (session: number) => number;
	glowcap_host_session_is_open: (session: number) => number;
	glowcap_host_session_feed_bytes: (
		session: number,
		bytes: number,
		len: number,
	) => number;
	glowcap_host_session_enliven: (
		session: number,
		sturdyrefUri: number,
		sturdyrefUriLen: number,
		outVow: number,
	) => number;
	glowcap_host_session_take_outbound: (
		session: number,
		outFrame: number,
		outPrefix: number,
		prefixCap: number,
		outPrefixLen: number,
	) => number;
	glowcap_managed_frame_release: (frame: number) => void;
	glowcap_host_last_error: (out: number, cap: number) => number;
};

const wasmBytes = await Deno.readFile(wasmPath);
// The module declares the behavior-dispatch and hosted-free imports. The real
// callbacks live in the `@glowcap/web` adapter; this smoke hosts no objects, so
// no-op stubs only need to exist for the module to instantiate.
const { instance } = await WebAssembly.instantiate(wasmBytes, {
	env: {
		glowcap_behavior_trampoline: (
			_ctx: number,
			_turn: number,
			_verbPtr: number,
			_verbLen: number,
			_argsPtr: number,
			_argsLen: number,
			_outReplyPtr: number,
		) => 0,
		glowcap_hosted_free_trampoline: (_ctx: number) => {},
	},
});
const raw = hostExports(instance.exports);
requireFunctions<HandshakeFunctions>(raw, {
	glowcap_host_new: 10,
	glowcap_host_release: 1,
	glowcap_host_sealed_designator_from_seed: 4,
	glowcap_host_session_open_dialed_locator: 3,
	glowcap_host_session_open_accepted: 9,
	glowcap_host_session_release: 1,
	glowcap_host_session_is_open: 1,
	glowcap_host_session_feed_bytes: 3,
	glowcap_host_session_enliven: 4,
	glowcap_host_session_take_outbound: 5,
	glowcap_managed_frame_release: 1,
	glowcap_host_last_error: 2,
});
const ex = raw;
const mem = ex.memory;

// The wasm heap can grow (invalidating old ArrayBuffers), so every view is
// materialized fresh against the current buffer.
const u8 = () => new Uint8Array(mem.buffer);
const dv = () => new DataView(mem.buffer);
const readU32 = (off: number) => dv().getUint32(off, true);

// Every staged block is 8-aligned, so a run of int64 words the library reads
// in place (a BigInt64Array argument) is never refused as misaligned.
for (const len of [1, 3, 5, 24]) {
	const blocks = [ex.glowcap_wasm_alloc(len), ex.glowcap_wasm_alloc(len)];
	for (const ptr of blocks) {
		if (ptr === 0 || ptr % 8 !== 0) throw new Error(`glowcap_wasm_alloc(${len}) returned unaligned block ${ptr}`);
	}
	for (const ptr of blocks) ex.glowcap_wasm_free(ptr, len);
}

// The wasm32 `GlowcapManagedFrame` byte offsets are target-specific (four-byte
// pointers and `usize`), so the module reports its own layout rather than the
// 64-bit host mirror in `abi.ts`. `glowcap_wasm_abi_layout` writes a blob of
// little-endian u32 words: for each struct in canonical order, the words are
// `name_hash, size, nfields, off_0 … off_{nfields-1}`: an FNV-1a identity
// over the struct's manifest prefix, then the offsets in field-declaration
// order. A cap=0 probe returns the total word count; allocate `count * 4`
// bytes and call again to fill. `GlowcapManagedFrame` is struct index 0
// (fields: bytes, len, shape, release, private_words), so its block is
// `hash, size, 5, bytes_off, len_off, …`.
function readLayout() {
	const count = ex.glowcap_wasm_abi_layout(0, 0);
	const ptr = ex.glowcap_wasm_alloc(count * 4);
	if (ptr === 0) throw new Error("wasm alloc failed for abi layout descriptor");
	try {
		if (ex.glowcap_wasm_abi_layout(ptr, count) !== count) {
			throw new Error("glowcap_wasm_abi_layout returned a short descriptor");
		}
		return layoutFromWasmDescriptor(
			new Uint32Array(mem.buffer.slice(ptr, ptr + count * 4)),
		);
	} finally {
		ex.glowcap_wasm_free(ptr, count * 4);
	}
}

const L = readLayout();
const MF_SIZE = L.MANAGED_FRAME_SIZE;
const MF_BYTES_OFF = L.MANAGED_FRAME_BYTES_OFF;
const MF_LEN_OFF = L.MANAGED_FRAME_LEN_OFF;

function writeBytes(bytes: Uint8Array): number {
	if (bytes.length === 0) return 0;
	const ptr = ex.glowcap_wasm_alloc(bytes.length);
	if (ptr === 0) throw new Error("wasm alloc failed");
	u8().set(bytes, ptr);
	return ptr;
}
const enc = new TextEncoder();
function writeStr(s: string): { ptr: number; len: number } {
	const bytes = enc.encode(s);
	return { ptr: writeBytes(bytes), len: bytes.length };
}
const free = (ptr: number, len: number) => ex.glowcap_wasm_free(ptr, len);

function lastHostError(): string {
	const cap = 256;
	const ptr = ex.glowcap_wasm_alloc(cap);
	try {
		const len = ex.glowcap_host_last_error(ptr, cap);
		return new TextDecoder().decode(u8().slice(ptr, ptr + Math.min(len, cap)));
	} finally {
		free(ptr, cap);
	}
}

function hostNew(seed: Uint8Array): number {
	// Durable identity followed by a session-key root, so every session this
	// host opens signs with its own key (ADR-0028). The wasm module draws no
	// entropy; the page supplies it, as the FFI bindings do.
	const seedWithRoot = new Uint8Array(64);
	seedWithRoot.set(seed.subarray(0, 32), 0);
	crypto.getRandomValues(seedWithRoot.subarray(32));
	const seedPtr = writeBytes(seedWithRoot);
	const outPtr = ex.glowcap_wasm_alloc(4);
	try {
		const rc = ex.glowcap_host_new(
			seedPtr,
			seedWithRoot.length,
			DEFAULT_FRAME_CAP,
			1, // verify_partner: the secure default
			CODEC_SYRUP,
			CAPTP_V1_0,
			FEATURE_FULL,
			0, // local_turn_budget: unbounded
			0, // release_on_drop: a browser release rides the finalizer (ADR-0025)
			outPtr,
		);
		if (rc !== OK) throw new Error(`glowcap_host_new failed: rc=${rc}`);
		return readU32(outPtr);
	} finally {
		free(seedPtr, seedWithRoot.length);
		free(outPtr, 4);
	}
}

/** The name a seed's Host holds on a sealed transport (ADR-0082). */
function sealedDesignatorFromSeed(seed: Uint8Array): string {
	const seedPtr = writeBytes(seed);
	const out = ex.glowcap_wasm_alloc(128);
	try {
		const rc = ex.glowcap_host_sealed_designator_from_seed(seedPtr, seed.length, out, 128);
		if (rc !== OK) throw new Error(`sealed_designator_from_seed failed: rc=${rc}`);
		return new TextDecoder().decode(u8().slice(out, out + 128));
	} finally {
		free(seedPtr, seed.length);
		free(out, 128);
	}
}

function openAccepted(host: number, transport: string, designator: string): number {
	// An address-scheme accept signs the accepted local address; the host
	// derives and retains the locator itself (no set_advertised_locator here).
	const t = writeStr(transport);
	const d = writeStr(designator);
	const outPtr = ex.glowcap_wasm_alloc(4);
	try {
		const rc = ex.glowcap_host_session_open_accepted(
			host,
			t.ptr,
			t.len,
			DESIGNATOR_SCHEME_ADDRESS,
			0,
			0,
			d.ptr,
			d.len,
			outPtr,
		);
		if (rc !== OK) throw new Error(`open_accepted failed: rc=${rc}`);
		return readU32(outPtr);
	} finally {
		free(t.ptr, t.len);
		free(d.ptr, d.len);
		free(outPtr, 4);
	}
}

function openDialed(host: number, transport: string, designator: string): number {
	// The host retains its own dial default and the locator travels whole as
	// one hintless view; no binding-side ensure precedes the open.
	const t = writeStr(transport);
	const d = writeStr(designator);
	const outPtr = ex.glowcap_wasm_alloc(4);
	const locator = ex.glowcap_wasm_alloc(L.LOCATOR_VIEW_SIZE);
	try {
		const view = dv();
		view.setUint32(locator + L.LOCATOR_VIEW_ABI_VERSION_OFF, LOCATOR_VIEW_ABI_VERSION, true);
		view.setUint32(locator + L.LOCATOR_VIEW_STRUCT_SIZE_OFF, L.LOCATOR_VIEW_SIZE, true);
		view.setUint32(locator + L.LOCATOR_VIEW_TRANSPORT_OFF, t.ptr, true);
		view.setUint32(locator + L.LOCATOR_VIEW_TRANSPORT_LEN_OFF, t.len, true);
		view.setUint32(locator + L.LOCATOR_VIEW_DESIGNATOR_OFF, d.ptr, true);
		view.setUint32(locator + L.LOCATOR_VIEW_DESIGNATOR_LEN_OFF, d.len, true);
		view.setUint32(locator + L.LOCATOR_VIEW_HINTS_OFF, 0, true);
		view.setUint32(locator + L.LOCATOR_VIEW_HINT_COUNT_OFF, 0, true);
		view.setUint32(locator + L.LOCATOR_VIEW_HINT_WIRE_FORM_OFF, HINTS_BOOLEAN_FALSE, true);
		const rc = ex.glowcap_host_session_open_dialed_locator(host, locator, outPtr);
		if (rc !== OK) throw new Error(`open_dialed_locator failed: rc=${rc}`);
		return readU32(outPtr);
	} finally {
		free(t.ptr, t.len);
		free(d.ptr, d.len);
		free(outPtr, 4);
		free(locator, L.LOCATOR_VIEW_SIZE);
	}
}

const sessionOpen = (session: number) => ex.glowcap_host_session_is_open(session) !== 0;

// Drain each transport-ready prefix/payload vector. Keeping the two chunks
// separate mirrors the real binding pump without allocating a combined wrapper.
function drainOutbound(session: number): Uint8Array[] {
	const frames: Uint8Array[] = [];
	const mf = ex.glowcap_wasm_alloc(MF_SIZE);
	const prefix = ex.glowcap_wasm_alloc(HOST_OUTBOUND_PREFIX_CAP);
	const prefixLen = ex.glowcap_wasm_alloc(4);
	try {
		for (;;) {
			const rc = ex.glowcap_host_session_take_outbound(
				session,
				mf,
				prefix,
				HOST_OUTBOUND_PREFIX_CAP,
				prefixLen,
			);
			if (rc === WOULD_BLOCK) break;
			if (rc !== OK) throw new Error(`take_outbound failed: rc=${rc}`);
			const bytesPtr = readU32(mf + MF_BYTES_OFF);
			const len = readU32(mf + MF_LEN_OFF);
			frames.push(u8().slice(prefix, prefix + readU32(prefixLen)));
			frames.push(u8().slice(bytesPtr, bytesPtr + len));
			ex.glowcap_managed_frame_release(mf);
		}
		return frames;
	} finally {
		free(prefixLen, 4);
		free(prefix, HOST_OUTBOUND_PREFIX_CAP);
		free(mf, MF_SIZE);
	}
}

// Feed an inbound buffer. The library owns framing and the tail, so one call
// moves the whole buffer; an empty buffer resumes frames the session held
// behind its handshake open.
function feedBytes(session: number, buf: Uint8Array): void {
	const bufPtr = buf.length === 0 ? 0 : writeBytes(buf);
	try {
		const rc = ex.glowcap_host_session_feed_bytes(session, bufPtr, buf.length);
		if (rc !== OK) throw new Error(`feed_bytes failed: rc=${rc}`);
	} finally {
		if (buf.length > 0) free(bufPtr, buf.length);
	}
}

function concat(a: Uint8Array, b: Uint8Array): Uint8Array<ArrayBuffer> {
	const out = new Uint8Array(a.length + b.length);
	out.set(a, 0);
	out.set(b, a.length);
	return out;
}

// ── The scenarios ──────────────────────────────────────────────────────────
type ScenarioResult = {
	transport: string;
	aliceOpen: boolean;
	bobOpen: boolean;
	mismatchRc: number;
	mismatchOutput: number;
	mismatchError: string;
	ok: boolean;
};

function runScenario(
	transport: string,
	designator: string,
	wrongDesignator: string,
): ScenarioResult {
	const alice = hostNew(new Uint8Array(32).fill(0x11));
	const bob = hostNew(new Uint8Array(32).fill(0x22));
	const bobSession = openAccepted(bob, transport, designator);
	const aliceSession = openDialed(alice, transport, designator);
	try {
		let aliceInbox = new Uint8Array(0);
		let bobInbox = new Uint8Array(0);
		let converged = false;
		for (let round = 0; round < 64; round++) {
			let moved = false;
			for (const frame of drainOutbound(aliceSession)) {
				bobInbox = concat(bobInbox, frame);
				moved = true;
			}
			for (const frame of drainOutbound(bobSession)) {
				aliceInbox = concat(aliceInbox, frame);
				moved = true;
			}
			if (aliceInbox.length > 0) {
				feedBytes(aliceSession, aliceInbox);
				aliceInbox = new Uint8Array(0);
				moved = true;
			}
			if (bobInbox.length > 0) {
				feedBytes(bobSession, bobInbox);
				bobInbox = new Uint8Array(0);
				moved = true;
			}
			if (sessionOpen(aliceSession) && sessionOpen(bobSession)) {
				converged = true;
				break;
			}
			if (!moved) break;
		}

		const aliceOpen = sessionOpen(aliceSession);
		const bobOpen = sessionOpen(bobSession);
		drainOutbound(aliceSession);
		const wrongSturdyref = writeStr(
			`ocapn://${encodeURIComponent(wrongDesignator)}.${transport}/s/d2lkZ2V0`,
		);
		const outVow = ex.glowcap_wasm_alloc(8);
		let mismatchRc = OK;
		let mismatchOutput = 0;
		let mismatchError = "";
		try {
			mismatchRc = ex.glowcap_host_session_enliven(
				aliceSession,
				wrongSturdyref.ptr,
				wrongSturdyref.len,
				outVow,
			);
			mismatchOutput = drainOutbound(aliceSession).length;
			mismatchError = lastHostError();
		} finally {
			free(wrongSturdyref.ptr, wrongSturdyref.len);
			free(outVow, 8);
		}
		return {
			transport,
			aliceOpen,
			bobOpen,
			mismatchRc,
			mismatchOutput,
			mismatchError,
			ok: converged && aliceOpen && bobOpen && mismatchRc === INVALID_ARGUMENT &&
				mismatchOutput === 0,
		};
	} finally {
		ex.glowcap_host_session_release(aliceSession);
		ex.glowcap_host_session_release(bobSession);
		ex.glowcap_host_release(alice);
		ex.glowcap_host_release(bob);
	}
}

const bobSeed = new Uint8Array(32).fill(0x22);
const aliceSeed = new Uint8Array(32).fill(0x11);
const results = [
	runScenario("tcp", "127.0.0.1:7099", "127.0.0.1:7999"),
	runScenario("noise-tcp", sealedDesignatorFromSeed(bobSeed), sealedDesignatorFromSeed(aliceSeed)),
];
const failed = results.find((result) => !result.ok);
if (failed) {
	console.error(
		`FAIL: wasm ${failed.transport} Host proof failed ` +
			`(alice open=${failed.aliceOpen}, bob open=${failed.bobOpen}, ` +
			`wrong-peer rc=${failed.mismatchRc}, outbound chunks=${failed.mismatchOutput}, ` +
			`error=${failed.mismatchError})`,
	);
	Deno.exit(1);
}
console.log(
	"PASS: wasm Hosts completed tcp and noise-tcp handshakes and refused wrong-peer enlivenment without output",
);
