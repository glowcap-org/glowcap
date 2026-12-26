// OCapN locator URIs: parse an `ocapn://` URI into a `Locator`, format one, and
// transport-owned locator constructors. Delegates the grammar to the core C ABI's
// `glowcap_uri_*` / `glowcap_locator_*` functions. `mod.ts` re-exports the
// public members.

import { decodeWireText, encodeWireText } from "./internal/wire_text.ts";
import { ocapnS as s } from "./internal/ffi/ocapn.ts";
import { ffi, NULL, type Ptr } from "./internal/ffi/runtime.ts";
import { L } from "./internal/layout.ts";
import { ab, outPointer, outUsize, readBytes } from "./internal/seam.ts";
import {
	BUFFER_TOO_SMALL,
	HINT_ALT_LOCATORS,
	HINT_BOOLEAN,
	HINT_BYTES,
	HINT_DIRECT_ADDRESSES,
	HINT_INTEGER,
	HINT_STRING,
	HINT_VIA,
	HINTS_BOOLEAN_FALSE,
	HINTS_MAP,
	INVALID_ARGUMENT,
	OK,
	TRANSPORT_ID,
	TRANSPORT_INPROC,
	TRANSPORT_IROH,
	TRANSPORT_KEYED_RELAY,
	TRANSPORT_KEYED_TCP,
	TRANSPORT_NOISE_RELAY,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_ONION,
	TRANSPORT_TCP,
	TRANSPORT_WEBRTC,
} from "@glowcap/abi";
import { check, GlowcapError } from "./errors.ts";
import { type CaptpVersion, captpVersionId } from "./value.ts";

export {
	HINT_ALT_LOCATORS,
	HINT_DIRECT_ADDRESSES,
	HINT_VIA,
	TRANSPORT_ID,
	TRANSPORT_INPROC,
	TRANSPORT_IROH,
	TRANSPORT_KEYED_RELAY,
	TRANSPORT_KEYED_TCP,
	TRANSPORT_NOISE_RELAY,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_ONION,
	TRANSPORT_TCP,
	TRANSPORT_WEBRTC,
};

//
// The `ocapn://<designator>.<transport>[?hints]` grammar is core OCapN
// vocabulary, defined once in libglowcap_ocapn's `glowcap_uri_*` / `glowcap_locator_*`
// surface (so no binding hand-rolls a percent codec). These helpers wrap that
// FFI: parse copies every borrowed view into JS strings before releasing the
// handle, and format renders through the same grammar.

/** A locator hint is text, bytes, a boolean, or a signed 64-bit bigint. */
export type HintValue = string | Uint8Array<ArrayBuffer> | boolean | bigint;
/** The wire form of an empty hint set: `boolean-false` is Goblins' `#f`, and `map` is a map that may be empty. The form
 * round-trips because a location signature verifies only over the form it signed. */
export type HintWireForm = "map" | "boolean-false";

/** A complete OCapN locator. URI parsing yields string-valued hints; the
 * driver/provider seam preserves every typed hint arm. */
export interface Locator {
	transport: string;
	designator: string;
	hints: Map<string, HintValue>;
	hintWireForm: HintWireForm;
}

function checkedWireForm(locator: Locator): HintWireForm {
	const form = locator.hintWireForm;
	if (form !== "map" && form !== "boolean-false") {
		throw new GlowcapError(INVALID_ARGUMENT, "unknown locator hint wire form");
	}
	if (form === "boolean-false" && locator.hints.size !== 0) {
		throw new GlowcapError(INVALID_ARGUMENT, "boolean-false cannot carry locator hints");
	}
	return form;
}

/** A peer locator paired with its opaque authority-bearing swissnum. */
export interface SturdyRef {
	readonly locator: Locator;
	/** The capability to reach the object. On a parsed sturdyref it is an
	 * accessor over a private field, so inspecting, logging, or spreading the
	 * sturdyref does not carry it. */
	readonly swissnum: Uint8Array<ArrayBuffer>;
}

class ParsedSturdyRef implements SturdyRef {
	readonly locator: Locator;
	readonly #swissnum: Uint8Array<ArrayBuffer>;

	constructor(locator: Locator, swissnum: Uint8Array<ArrayBuffer>) {
		this.locator = locator;
		this.#swissnum = swissnum;
	}

	get swissnum(): Uint8Array<ArrayBuffer> {
		return this.#swissnum;
	}
}

/** Internal owner for the opaque locator handle exported by
 * `libglowcap_ocapn`. Driver and provider calls borrow only its POD view. */
export class OwnedLocator {
	#raw: Ptr;

	private constructor(raw: Ptr) {
		if (raw === NULL) {
			throw new GlowcapError(INVALID_ARGUMENT, "OCapN returned a null locator handle");
		}
		this.#raw = raw;
	}

	static create(locator: Locator): OwnedLocator {
		const wireForm = checkedWireForm(locator);
		const transport = encodeWireText(locator.transport);
		const designator = encodeWireText(locator.designator);
		const out = new Uint8Array(L.ptrSize);
		check(s.glowcap_locator_new(
			ab(transport),
			BigInt(transport.length),
			ab(designator),
			BigInt(designator.length),
			wireForm === "map" ? HINTS_MAP : HINTS_BOOLEAN_FALSE,
			ab(out),
		));
		const owned = new OwnedLocator(outPointer(out));
		try {
			for (const [name, value] of locator.hints) {
				const nameBytes = encodeWireText(name);
				let rc: number;
				if (typeof value === "string") {
					const bytes = encodeWireText(value);
					rc = s.glowcap_locator_add_string(
						owned.#raw,
						ab(nameBytes),
						BigInt(nameBytes.length),
						ab(bytes),
						BigInt(bytes.length),
					);
				} else if (value instanceof Uint8Array) {
					rc = s.glowcap_locator_add_bytes(
						owned.#raw,
						ab(nameBytes),
						BigInt(nameBytes.length),
						ab(value),
						BigInt(value.length),
					);
				} else if (typeof value === "boolean") {
					rc = s.glowcap_locator_add_boolean(
						owned.#raw,
						ab(nameBytes),
						BigInt(nameBytes.length),
						value ? 1 : 0,
					);
				} else {
					if (typeof value !== "bigint" || BigInt.asIntN(64, value) !== value) {
						throw new GlowcapError(
							INVALID_ARGUMENT,
							"locator integer hint must fit a signed 64-bit integer",
						);
					}
					rc = s.glowcap_locator_add_integer(
						owned.#raw,
						ab(nameBytes),
						BigInt(nameBytes.length),
						value,
					);
				}
				check(rc);
			}
			return owned;
		} catch (error) {
			owned.release();
			throw error;
		}
	}

	static adopt(raw: Ptr): OwnedLocator {
		return new OwnedLocator(raw);
	}

	static cloneView(view: Uint8Array<ArrayBuffer>): OwnedLocator {
		const out = new Uint8Array(L.ptrSize);
		check(s.glowcap_locator_clone(ab(view), ab(out)));
		return new OwnedLocator(outPointer(out));
	}

	borrowView(): Ptr {
		if (this.#raw === NULL) {
			throw new GlowcapError(INVALID_ARGUMENT, "locator handle is released");
		}
		const out = new Uint8Array(L.ptrSize);
		check(s.glowcap_locator_borrow_view(this.#raw, ab(out)));
		return outPointer(out);
	}

	release(): void {
		if (this.#raw === NULL) return;
		s.glowcap_locator_release(this.#raw);
		this.#raw = NULL;
	}

	value(): Locator {
		if (this.#raw === NULL) {
			throw new GlowcapError(INVALID_ARGUMENT, "locator handle is released");
		}
		const countOut = new Uint8Array(L.ptrSize);
		check(s.glowcap_locator_hint_count(this.#raw, ab(countOut)));
		const hints = new Map<string, HintValue>();
		for (let index = 0; index < Number(outUsize(countOut)); index++) {
			const bytes = new Uint8Array(L.LOCATOR_HINT_VIEW_SIZE);
			check(s.glowcap_locator_hint_at(this.#raw, BigInt(index), ab(bytes)));
			const hint = new DataView(bytes.buffer);
			const name = decodeWireText(readBytes(
				L.getPtr(hint, L.LOCATOR_HINT_VIEW_NAME_OFF),
				L.getUsize(hint, L.LOCATOR_HINT_VIEW_NAME_LEN_OFF),
			));
			const kind = hint.getUint32(L.LOCATOR_HINT_VIEW_KIND_OFF, true);
			let value: HintValue;
			if (kind === HINT_STRING) {
				value = decodeWireText(readBytes(
					L.getPtr(hint, L.LOCATOR_HINT_VIEW_BYTES_OFF),
					L.getUsize(hint, L.LOCATOR_HINT_VIEW_BYTES_LEN_OFF),
				));
			} else if (kind === HINT_BYTES) {
				value = ab(readBytes(
					L.getPtr(hint, L.LOCATOR_HINT_VIEW_BYTES_OFF),
					L.getUsize(hint, L.LOCATOR_HINT_VIEW_BYTES_LEN_OFF),
				));
			} else if (kind === HINT_BOOLEAN) {
				const raw = hint.getUint8(L.LOCATOR_HINT_VIEW_BOOLEAN_VALUE_OFF);
				if (raw > 1) {
					throw new GlowcapError(
						INVALID_ARGUMENT,
						"OCapN returned an invalid boolean hint",
					);
				}
				value = raw !== 0;
			} else if (kind === HINT_INTEGER) {
				value = hint.getBigInt64(L.LOCATOR_HINT_VIEW_INTEGER_VALUE_OFF, true);
			} else {
				throw new GlowcapError(
					INVALID_ARGUMENT,
					`OCapN returned locator hint kind ${kind}, outside the typed hint ABI`,
				);
			}
			hints.set(name, value);
		}

		const wireOut = new Uint8Array(4);
		check(s.glowcap_locator_hint_wire_form(this.#raw, ab(wireOut)));
		const wire = new DataView(wireOut.buffer).getUint32(0, true);
		if (wire !== HINTS_MAP && wire !== HINTS_BOOLEAN_FALSE) {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				"OCapN returned an unknown locator hint wire form",
			);
		}

		return {
			transport: readLocatorField(s.glowcap_locator_transport, this.#raw),
			designator: readLocatorField(s.glowcap_locator_designator, this.#raw),
			hints,
			hintWireForm: wire === HINTS_MAP ? "map" : "boolean-false",
		};
	}
}

const KEY_DESIGNATOR = /^[0-9a-f]{64}$/;

/** Whether `value` is a key designator: an Ed25519 public key as 64 lowercase
 * hexadecimal characters, the form a keyed transport names its peers by.
 * Check an untrusted designator with it before using it as a table key or
 * pinning a channel to it. */
export function isKeyDesignator(value: string): boolean {
	return KEY_DESIGNATOR.test(value);
}

const SEALED_DESIGNATOR = /^[0-9a-f]{128}$/;

/** Whether `value` is a sealed designator: a key designator followed by the
 * fingerprint of an ML-DSA-87 key, 128 lowercase hexadecimal characters, the
 * form `noise-tcp` and `noise-relay` name their peers by. */
export function isSealedDesignator(value: string): boolean {
	return SEALED_DESIGNATOR.test(value);
}

/** A locator carrying no hints, for a caller that holds only a transport and
 * a designator. The wire form matches the core's empty-hints default. */
export function bareLocator(transport: string, designator: string): Locator {
	return { transport, designator, hints: new Map(), hintWireForm: "boolean-false" };
}

/** `run` rather than `use`, because React 19 named a hook `use()` and the lint
 * that enforces hook ordering matches on the name. This is a resource bracket
 * in a binding that renders nothing, and the rule cannot know that. */
export function withOwnedLocator<T>(locator: Locator, run: (owned: OwnedLocator) => T): T {
	const owned = OwnedLocator.create(locator);
	try {
		return run(owned);
	} finally {
		owned.release();
	}
}

/** Read the hint `name` from a locator as a string. Returns `undefined` when the hint is absent or holds a non-string
 * value. */
export function stringHint(locator: Locator, name: string): string | undefined {
	const value = locator.hints.get(name);
	return typeof value === "string" ? value : undefined;
}

/** Render a peer locator with text hints. Both empty forms canonicalize to
 * no query. Use encodePeerLocator to preserve the signed wire form. */
export function formatLocatorUri(locator: Locator): string {
	checkedWireForm(locator);
	return formatUri(locator.transport, locator.designator, null, locator.hints);
}

// Read a (pointer, length) view pair the locator accessors fill, decoding the
// borrowed bytes into a JS string. A zero length (or NULL pointer) is "".
function readLocatorView(
	ptrBuf: Uint8Array<ArrayBuffer>,
	lenBuf: Uint8Array<ArrayBuffer>,
): string {
	const len = Number(outUsize(lenBuf));
	if (len === 0) return "";
	const ptr = outPointer(ptrBuf);
	if (ptr === NULL) return "";
	return decodeWireText(new Uint8Array(ffi.readMemory(ptr, len)));
}

function readLocatorField(
	fn: (
		loc: Ptr,
		p: Uint8Array<ArrayBuffer>,
		l: Uint8Array<ArrayBuffer>,
	) => number,
	loc: Ptr,
): string {
	const ptrBuf = new Uint8Array(8), lenBuf = new Uint8Array(8);
	check(fn(loc, ab(ptrBuf), ab(lenBuf)));
	return readLocatorView(ptrBuf, lenBuf);
}

/** Parse an `ocapn://` peer URI through the core grammar. */
export function parseLocator(uri: string): Locator {
	// Same empty-input refusal as `designatorHostPort`, for the same
	// null-pointer boundary reason.
	if (uri.length === 0) {
		throw new GlowcapError(INVALID_ARGUMENT, "locator is empty");
	}
	const uriBytes = encodeWireText(uri);
	const outLoc = new Uint8Array(8);
	check(s.glowcap_uri_parse_peer(
		ab(uriBytes),
		BigInt(uriBytes.length),
		ab(outLoc),
	));
	const owned = OwnedLocator.adopt(outPointer(outLoc));
	try {
		return owned.value();
	} finally {
		owned.release();
	}
}

/** Parse an `ocapn://.../s/<swiss>` sturdyref under its CapTP profile
 * without losing authority. */
export function parseSturdyRef(uri: string, captpVersion: CaptpVersion): SturdyRef {
	const uriBytes = encodeWireText(uri);
	const out = new Uint8Array(L.ptrSize);
	check(s.glowcap_uri_parse_sturdyref(
		captpVersionId(captpVersion),
		ab(uriBytes),
		BigInt(uriBytes.length),
		ab(out),
	));
	const raw = outPointer(out);
	try {
		const viewOut = new Uint8Array(L.ptrSize);
		check(s.glowcap_sturdyref_borrow_locator(raw, ab(viewOut)));
		const view = outPointer(viewOut);
		if (view === NULL) {
			throw new GlowcapError(INVALID_ARGUMENT, "OCapN returned a null sturdyref locator");
		}
		const ownedLocator = OwnedLocator.cloneView(
			new Uint8Array(ffi.readMemory(view, L.LOCATOR_VIEW_SIZE)),
		);
		let locator: Locator;
		try {
			locator = ownedLocator.value();
		} finally {
			ownedLocator.release();
		}

		const ptrOut = new Uint8Array(L.ptrSize);
		const lenOut = new Uint8Array(L.ptrSize);
		check(s.glowcap_sturdyref_swissnum(raw, ab(ptrOut), ab(lenOut)));
		return new ParsedSturdyRef(locator, ab(readBytes(outPointer(ptrOut), outUsize(lenOut))));
	} finally {
		s.glowcap_sturdyref_release(raw);
	}
}

/** Format a peer locator as an `ocapn://<designator>.<transport>[?hints]` URI
 * through the core grammar. */
export function formatPeerUri(
	transport: string,
	designator: string,
	hints: Map<string, string> = new Map(),
): string {
	return formatUri(transport, designator, null, hints);
}

/** Add opaque swiss authority to a typed peer locator and render a sturdyref. */
export function formatSturdyRef(
	locator: Locator,
	swissnum: string | Uint8Array,
	captpVersion: CaptpVersion,
): string {
	checkedWireForm(locator);
	const bytes = swissnum instanceof Uint8Array ? new Uint8Array(swissnum) : encodeWireText(swissnum);
	return formatUri(locator.transport, locator.designator, bytes, locator.hints, captpVersion);
}

function formatUri(
	transport: string,
	designator: string,
	swissnum: Uint8Array<ArrayBuffer> | null,
	hints: ReadonlyMap<string, HintValue>,
	captpVersion: CaptpVersion | null = null,
): string {
	const t = encodeWireText(transport), d = encodeWireText(designator);
	const keys: Uint8Array<ArrayBuffer>[] = [],
		vals: Uint8Array<ArrayBuffer>[] = [];
	for (const [k, v] of hints) {
		keys.push(encodeWireText(k));
		if (typeof v !== "string") {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				`locator hint ${JSON.stringify(k)} has no lossless URI spelling`,
			);
		}
		vals.push(encodeWireText(v));
	}
	function callFormat(
		out: Uint8Array<ArrayBuffer> | null,
		cap: number,
		outLen: Uint8Array<ArrayBuffer>,
	): number {
		const keyPtrs = pointerArray(keys), keyLens = lengthArray(keys);
		const valPtrs = pointerArray(vals), valLens = lengthArray(vals);
		return swissnum === null
			? s.glowcap_uri_format_peer(
				ab(t),
				BigInt(t.length),
				ab(d),
				BigInt(d.length),
				keyPtrs,
				keyLens,
				valPtrs,
				valLens,
				BigInt(keys.length),
				out,
				BigInt(cap),
				ab(outLen),
			)
			: s.glowcap_uri_format_sturdyref(
				captpVersionId(captpVersion!),
				ab(t),
				BigInt(t.length),
				ab(d),
				BigInt(d.length),
				ab(swissnum),
				BigInt(swissnum.length),
				keyPtrs,
				keyLens,
				valPtrs,
				valLens,
				BigInt(keys.length),
				out,
				BigInt(cap),
				ab(outLen),
			);
	}
	const probeLen = new Uint8Array(8);
	const probeRc = callFormat(null, 0, ab(probeLen));
	let cap = Number(outUsize(probeLen));
	if (probeRc !== BUFFER_TOO_SMALL) {
		check(probeRc);
		if (cap === 0) return "";
	}
	for (;;) {
		const out = new Uint8Array(cap), outLen = new Uint8Array(8);
		const rc = callFormat(ab(out), cap, ab(outLen));
		const need = Number(outUsize(outLen));
		if (rc === OK) return decodeWireText(out.subarray(0, need));
		if (rc === BUFFER_TOO_SMALL && need > cap) {
			cap = need;
			continue;
		}
		check(rc);
	}
}

// Build a `const uint8_t **` array of pointers into the given byte buffers, and
// the parallel `const size_t *` length array, for the format FFI. The buffers
// must outlive the call (they do; they are locals of the caller above). Entry
// width is the target's pointer width, so the arrays go through the active
// layout's accessors like every other pointer-carrying structure.
function pointerArray(
	bufs: Uint8Array<ArrayBuffer>[],
): Uint8Array<ArrayBuffer> {
	const arr = new Uint8Array(L.ptrSize * bufs.length);
	const dv = new DataView(arr.buffer);
	for (let i = 0; i < bufs.length; i++) L.setPtr(dv, i * L.ptrSize, ffi.pointerOf(bufs[i]));
	return arr as Uint8Array<ArrayBuffer>;
}

function lengthArray(bufs: Uint8Array<ArrayBuffer>[]): Uint8Array<ArrayBuffer> {
	const arr = new Uint8Array(L.ptrSize * bufs.length);
	const dv = new DataView(arr.buffer);
	for (let i = 0; i < bufs.length; i++) L.setUsize(dv, i * L.ptrSize, bufs[i].length);
	return arr as Uint8Array<ArrayBuffer>;
}

/** Split a bare designator as `host:port` through the core grammar
 * (`glowcap_designator_host_port`). Prefer this over minting a peer URI
 * just to call `parseLocator`. */
export function designatorHostPort(designator: string): { hostname: string; port: number } {
	// A zero-length buffer crosses the FFI as a null pointer, so the archive
	// would truthfully answer null-pointer for what is really empty input.
	// The refusal the caller can act on is the grammar's own: not an address.
	if (designator.length === 0) {
		throw new GlowcapError(INVALID_ARGUMENT, "designator is empty");
	}
	const data = encodeWireText(designator);
	const hPtr = new Uint8Array(8), hLen = new Uint8Array(8);
	const portBuf = new Uint8Array(2);
	check(s.glowcap_designator_host_port(
		ab(data),
		BigInt(data.length),
		ab(hPtr),
		ab(hLen),
		ab(portBuf),
	));
	return {
		hostname: readLocatorView(hPtr, hLen),
		port: new DataView(portBuf.buffer).getUint16(0, true),
	};
}

/** Encode a complete typed locator as the canonical signed handoff record. */
export function encodePeerLocator(locator: Locator): Uint8Array {
	const outLoc = new Uint8Array(8), outLen = new Uint8Array(8);
	withOwnedLocator(
		locator,
		(owned) => check(s.glowcap_locator_record_encode(owned.borrowView(), ab(outLoc), ab(outLen))),
	);
	const ptr = outPointer(outLoc);
	const len = outUsize(outLen);
	try {
		return readBytes(ptr, len);
	} finally {
		s.glowcap_locator_record_bytes_release(ptr, len);
	}
}
