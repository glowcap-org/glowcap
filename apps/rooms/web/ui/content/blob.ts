// Materialize only the requested byte view for the browser media viewer.
import { blobType } from "../state/chat/media.ts";

export function blobOf(bytes: Uint8Array, mime: string): Blob {
	const own = new Uint8Array(bytes.byteLength);
	own.set(bytes);
	return new Blob([own.buffer], { type: blobType(mime) });
}
