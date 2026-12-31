// A browser File projected onto the transport-neutral attachment source seam.

import type { AttachmentSource } from "../../../lib/attachment.ts";
import { isSvg } from "../state/chat/media.ts";
import { svgSize } from "./svg_picture.ts";

/** One browser file as the shared attachment layer reads it. The description
 * is also validated before Send clears the composer, so refusal preserves the
 * reader's draft and attached chips. */
export async function pickedSource(
	file: File,
): Promise<AttachmentSource & { size: number; read: NonNullable<AttachmentSource["read"]> }> {
	const mime = file.type || "application/octet-stream";
	let dimensions: { width?: number; height?: number } = {};
	if (mime.startsWith("image/")) {
		try {
			dimensions = await measured(file, mime);
		} catch { /* Unsupported images still have ordinary downloadable bytes. */ }
	}
	return {
		...dimensions,
		name: file.name,
		mime,
		size: file.size,
		read: async (offset: number, length: number) =>
			new Uint8Array(await file.slice(offset, offset + length).arrayBuffer()),
	};
}

/** A picture's size as a reader's tile reserves it. An SVG declares its own,
 * which a bitmap decode does not read, and one that draws nothing has none. */
async function measured(file: File, mime: string): Promise<{ width?: number; height?: number }> {
	if (isSvg(mime)) return await svgSize(file) ?? {};
	const bitmap = await createImageBitmap(file);
	try {
		return { width: bitmap.width, height: bitmap.height };
	} finally {
		bitmap.close();
	}
}
