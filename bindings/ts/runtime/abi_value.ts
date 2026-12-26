// C-ABI value projection: encode a JS `Argument` into the C ABI's flat
// `GlowcapArgument` structs and decode them back. The one place the ABI struct
// layout is spelled: every size and field offset comes from the active layout
// `L`, and pointer-width fields go through its width-aware accessors, so the
// same body projects the 64-bit dlopen targets and the wasm32 browser module.
// Zig alone owns the CapTP wire codecs and protocol semantics.
// All of this is package-internal: the peer/vat/connection
// modules import what they need (`encodeArgs`, `readArg`, `readArgArray`,
// `refStruct`); the barrel exposes none of it. `encodeArg`, `readReference`,
// and `writeReference` are module-private, used only by their exported wrappers.

import { decodeWireText, encodeWireText } from "./internal/wire_text.ts";
import { ffi, NULL, type Ptr } from "./internal/ffi/runtime.ts";
import { L } from "./internal/layout.ts";
import { readBytes } from "./internal/seam.ts";
import {
	ARG_BIG_INTEGER,
	ARG_BOOLEAN,
	ARG_BYTES,
	ARG_ERROR,
	ARG_FLOAT64,
	ARG_INTEGER,
	ARG_INTEGERS,
	ARG_KEYWORD,
	ARG_LIST,
	ARG_REFERENCE,
	ARG_SET,
	ARG_STRING,
	ARG_STRUCT,
	ARG_SYMBOL,
	ARG_TAGGED,
	ARG_VOID,
	INTERNAL,
	UNSUPPORTED_VALUE,
} from "@glowcap/abi";
import { GlowcapError } from "./errors.ts";
import { type Argument, isReference, Kw, liveRefId, PSet, PStruct, Ref, refFromId, Sym, Tagged } from "./value.ts";

// Scalar text follows the interface bounds contract. TextEncoder replaces
// unpaired surrogates with U+FFFD. Names still require exact identity.
const TEXT_ENCODER = new TextEncoder();
const EMPTY_ARGS = new Uint8Array(0);

function writeReference(dv: DataView, off: number, id: bigint): void {
	dv.setBigUint64(off + L.REF_ID_OFF, id, true);
}

/** One borrowed C argument for a synchronous batch of already parked retains. */
export function parkedReferenceSlot(): (id: bigint) => Uint8Array<ArrayBuffer> {
	const bytes = new Uint8Array(L.REF_SIZE);
	const view = new DataView(bytes.buffer);
	return (id) => {
		writeReference(view, 0, id);
		return bytes;
	};
}

export function refStruct(ref: Ref): Uint8Array {
	const buf = new Uint8Array(L.REF_SIZE);
	writeReference(new DataView(buf.buffer), 0, liveRefId(ref));
	return buf;
}

/** The capability each promise among send arguments travels as (ADR-0068).
 * Only the far send and tell paths supply one; everywhere else a promise is
 * an unsupported argument value. */
export type LoweredPromises = ReadonlyMap<Promise<unknown>, Ref>;

/** Visit each promise in `arg`, at any depth, in argument order. */
export function forEachPromise(arg: unknown, visit: (promise: Promise<unknown>) => void): void {
	if (arg instanceof Promise) visit(arg);
	else if (Array.isArray(arg)) { for (const item of arg) forEachPromise(item, visit); }
	else if (arg instanceof PSet) forEachPromise(arg.items, visit);
	else if (arg instanceof Tagged) forEachPromise(arg.value, visit);
	else if (arg instanceof PStruct) { for (const entry of arg.entries) forEachPromise(entry?.[1], visit); }
}

// Encodes args into one contiguous Uint8Array of ARG_SIZE structs, pushing any
// backing byte/child buffers onto `keep` so they outlive the FFI call. Encoding
// makes no FFI call: `ffi.pointerOf` stages a buffer for the next call alone,
// so the one that reads these arguments must be that call. A promise is
// therefore lowered before encoding and looked up here.
export function encodeArgs(args: Argument[], keep: Uint8Array[], lower?: LoweredPromises): Uint8Array {
	const count = args.length;
	if (count === 0) return EMPTY_ARGS;
	const buf = new Uint8Array(L.ARG_SIZE * count);
	const dv = new DataView(buf.buffer);
	// Visit every slot so a sparse hole reaches the unsupported-value refusal.
	for (let i = 0; i < count; i++) encodeArg(dv, i * L.ARG_SIZE, args[i], keep, lower);
	keep.push(buf);
	return buf;
}

function encodeArg(
	dv: DataView,
	off: number,
	arg: unknown,
	keep: Uint8Array[],
	lower: LoweredPromises | undefined,
): void {
	const setBytes = (kind: number, bytes: Uint8Array) => {
		keep.push(bytes);
		dv.setUint32(off + L.ARG_KIND_OFF, kind, true);
		L.setPtr(dv, off + L.ARG_BYTES_OFF, ffi.pointerOf(bytes));
		L.setUsize(dv, off + L.ARG_BYTES_LEN_OFF, bytes.length);
	};
	if (typeof arg === "bigint") {
		if (arg < -(2n ** 63n) || arg >= 2n ** 63n) {
			// Outside the C ABI int64: ARG_BIG_INTEGER carries the canonical decimal
			// digits in bytes/bytes_len and the sign in boolean (ADR-0005).
			const negative = arg < 0n;
			setBytes(
				ARG_BIG_INTEGER,
				TEXT_ENCODER.encode((negative ? -arg : arg).toString()),
			);
			dv.setUint32(off + L.ARG_BOOLEAN_OFF, negative ? 1 : 0, true);
		} else {
			dv.setUint32(off + L.ARG_KIND_OFF, ARG_INTEGER, true);
			dv.setBigInt64(off + L.ARG_INTEGER_OFF, arg, true);
		}
	} else if (typeof arg === "number") {
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_FLOAT64, true);
		dv.setFloat64(off + L.ARG_FLOAT64_OFF, arg, true);
	} else if (typeof arg === "boolean") {
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_BOOLEAN, true);
		dv.setUint32(off + L.ARG_BOOLEAN_OFF, arg ? 1 : 0, true);
	} else if (arg instanceof BigInt64Array) {
		// One run of int64 words lent in place. An empty run writes a null pointer.
		setBytes(ARG_INTEGERS, new Uint8Array(arg.buffer, arg.byteOffset, arg.byteLength));
	} else if (arg instanceof Uint8Array) {
		setBytes(ARG_BYTES, arg);
	} else if (arg instanceof Sym) {
		setBytes(ARG_SYMBOL, encodeWireText(arg.value));
	} else if (arg instanceof Kw) {
		setBytes(ARG_KEYWORD, encodeWireText(arg.value));
	} else if (typeof arg === "string") {
		setBytes(ARG_STRING, TEXT_ENCODER.encode(arg));
	} else if (arg instanceof Error) {
		// Returning an Error fulfills with an OCapN Error value. Throwing it is
		// the separate operation that breaks a reply.
		setBytes(ARG_ERROR, TEXT_ENCODER.encode(arg.message));
	} else if (arg === null) {
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_VOID, true);
	} else if (isReference(arg)) {
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_REFERENCE, true);
		writeReference(dv, off + L.ARG_REFERENCE_OFF, liveRefId(arg));
	} else if (arg instanceof Promise) {
		const ref = lower?.get(arg);
		if (ref === undefined) {
			throw new GlowcapError(UNSUPPORTED_VALUE, "a promise is passable only as a send or tell argument");
		}
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_REFERENCE, true);
		writeReference(dv, off + L.ARG_REFERENCE_OFF, liveRefId(ref));
	} else if (Array.isArray(arg)) {
		writeItems(ARG_LIST, arg);
	} else if (arg instanceof PSet) {
		writeItems(ARG_SET, arg.items);
	} else if (arg instanceof Tagged) {
		setBytes(ARG_TAGGED, encodeWireText(arg.tag));
		writeItems(ARG_TAGGED, arg.value);
	} else if (arg instanceof PStruct) {
		dv.setUint32(off + L.ARG_KIND_OFF, ARG_STRUCT, true);
		const child = encodeStructEntries(arg.entries, keep, lower);
		L.setPtr(dv, off + L.ARG_ITEMS_OFF, ffi.pointerOf(child));
		L.setUsize(dv, off + L.ARG_ITEMS_LEN_OFF, arg.entries.length * 2);
	} else {
		throw new GlowcapError(UNSUPPORTED_VALUE, "unsupported argument value");
	}

	function writeItems(kind: number, items: Argument[]): void {
		dv.setUint32(off + L.ARG_KIND_OFF, kind, true);
		const child = encodeArgs(items, keep, lower);
		L.setPtr(dv, off + L.ARG_ITEMS_OFF, ffi.pointerOf(child));
		L.setUsize(dv, off + L.ARG_ITEMS_LEN_OFF, items.length);
	}
}

function encodeStructEntries(
	entries: Array<readonly [string, Argument]>,
	keep: Uint8Array[],
	lower: LoweredPromises | undefined,
): Uint8Array {
	const count = entries.length;
	if (count === 0) return EMPTY_ARGS;
	const buf = new Uint8Array(L.ARG_SIZE * count * 2);
	const dv = new DataView(buf.buffer);
	for (let i = 0; i < count; i++) {
		const entry = entries[i];
		if (typeof entry?.[0] !== "string") {
			throw new GlowcapError(UNSUPPORTED_VALUE, "Struct entries must be String/value pairs");
		}
		const [key, value] = entry;
		encodeArg(dv, i * 2 * L.ARG_SIZE, key, keep, undefined);
		encodeArg(dv, (i * 2 + 1) * L.ARG_SIZE, value, keep, lower);
	}
	keep.push(buf);
	return buf;
}

function readReference(view: DataView, off: number): Ref {
	return refFromId(view.getBigUint64(off + L.REF_ID_OFF, true));
}

export function readArg(view: DataView, off: number): Argument {
	// The `(bytes, len)` and `(items, len)` pairs each appear in several arms; read
	// them through one spelling so the ARG struct layout lives in one place.
	const argBytes = () =>
		readBytes(
			L.getPtr(view, off + L.ARG_BYTES_OFF),
			L.getUsize(view, off + L.ARG_BYTES_LEN_OFF),
		);
	const argString = () => decodeWireText(argBytes());
	const argItems = () =>
		readArgArray(
			L.getPtr(view, off + L.ARG_ITEMS_OFF),
			L.getUsize(view, off + L.ARG_ITEMS_LEN_OFF),
		);
	const kind = view.getUint32(off + L.ARG_KIND_OFF, true);
	switch (kind) {
		case ARG_INTEGER:
			return view.getBigInt64(off + L.ARG_INTEGER_OFF, true);
		case ARG_FLOAT64:
			return view.getFloat64(off + L.ARG_FLOAT64_OFF, true);
		case ARG_BOOLEAN:
			return view.getUint32(off + L.ARG_BOOLEAN_OFF, true) !== 0;
		case ARG_INTEGERS:
			return new BigInt64Array(argBytes().slice().buffer);
		case ARG_BYTES:
			return argBytes();
		case ARG_STRING:
			return argString();
		case ARG_SYMBOL:
			return new Sym(argString());
		case ARG_ERROR:
			return new Error(argString());
		case ARG_REFERENCE:
			return readReference(view, off + L.ARG_REFERENCE_OFF);
		case ARG_LIST:
			return argItems();
		case ARG_SET:
			return new PSet(argItems());
		case ARG_TAGGED:
			return new Tagged(argString(), argItems());
		case ARG_KEYWORD:
			return new Kw(argString());
		case ARG_VOID:
			return null;
		case ARG_BIG_INTEGER: {
			// Canonical decimal digits + sign flag back to a JS bigint (ADR-0005).
			const magnitude = BigInt(argString());
			return view.getUint32(off + L.ARG_BOOLEAN_OFF, true) !== 0 ? -magnitude : magnitude;
		}
		case ARG_STRUCT:
			return readStruct(
				L.getPtr(view, off + L.ARG_ITEMS_OFF),
				L.getUsize(view, off + L.ARG_ITEMS_LEN_OFF),
			);
		default:
			throw new GlowcapError(
				INTERNAL,
				`glowcap ABI returned unknown argument kind ${kind}`,
			);
	}
}

function readStruct(ptrValue: Ptr, len: bigint): PStruct {
	if (len % 2n !== 0n) {
		throw new GlowcapError(INTERNAL, "glowcap ABI returned an odd Struct item count");
	}
	if (ptrValue === NULL || len === 0n) return new PStruct([]);
	const count = Number(len);
	const view = new DataView(ffi.readMemory(ptrValue, count * L.ARG_SIZE));
	const entries: Array<readonly [string, Argument]> = [];
	for (let i = 0; i < count; i += 2) {
		const key = readArg(view, i * L.ARG_SIZE);
		if (typeof key !== "string") {
			throw new GlowcapError(INTERNAL, "glowcap ABI returned a non-String Struct key");
		}
		entries.push([key, readArg(view, (i + 1) * L.ARG_SIZE)]);
	}
	return new PStruct(entries);
}

export function readArgArray(ptrValue: Ptr, len: bigint): Argument[] {
	if (ptrValue === NULL || len === 0n) return [];
	const view = new DataView(ffi.readMemory(ptrValue, Number(len) * L.ARG_SIZE));
	const out: Argument[] = [];
	for (let i = 0; i < Number(len); i++) out.push(readArg(view, i * L.ARG_SIZE));
	return out;
}
