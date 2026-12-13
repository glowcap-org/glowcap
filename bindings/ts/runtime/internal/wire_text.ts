// OCapN text is already framed. A leading U+FEFF is content, and replacing
// malformed input with U+FFFD could address a different publication or verb.
import { INVALID_ARGUMENT } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

export function checkWireText(text: string): void {
	if (typeof text !== "string" || /\p{Surrogate}/u.test(text)) {
		throw new GlowcapError(INVALID_ARGUMENT, "expected a well-formed Unicode string");
	}
}

export function encodeWireText(text: string): Uint8Array<ArrayBuffer> {
	checkWireText(text);
	return encoder.encode(text);
}

export function decodeWireText(bytes: Uint8Array): string {
	try {
		return decoder.decode(bytes);
	} catch {
		throw new GlowcapError(INVALID_ARGUMENT, "invalid UTF-8 text");
	}
}
