// Drawing a posted SVG the way a posted PNG is drawn.
//
// An SVG is a document, and a document carries script, so this page never
// holds one under a URL a reader could open (`media.ts`). Decoded as an image
// it runs no script and loads nothing, so it is decoded once that way, from a
// URL revoked as soon as it has, and drawn to a PNG. What a reader sees is
// that PNG. What a reader saves is still the file's own bytes.

import { MAX_ATTACHMENT_BYTES } from "../../lib/limits.ts";

/** The longest side, in device pixels, an SVG is drawn at. A vector has no
 * size of its own past the one it declares, and this keeps one drawing near
 * the memory a large photo takes. */

const LONGEST_SIDE = 2048;
const MAX_ACTIVE = 2;
const MAX_ACTIVE_SOURCE_BYTES = MAX_ATTACHMENT_BYTES;
const MAX_WAITING = 12;
const MAX_RETAINED_BYTES = 32 * 1024 * 1024;

export interface SvgPicture {
	readonly url: string;
	readonly width: number;
	readonly height: number;
}

export interface HeldSvgPicture {
	readonly view: SvgPicture;
	release(): void;
}

/** The page admits only bounded canvas work and charges both encoded and
 * decoded PNG bytes until the attachment's display releases its preview. */
export class SvgPictures {
	#active = 0;
	#bytes = 0;
	#sourceBytes = 0;
	readonly #waiting: Array<() => void> = [];

	async draw(
		source: () => Blob | null,
		scale: number,
		current: () => boolean,
	): Promise<HeldSvgPicture | "deferred" | null> {
		if (this.#active === MAX_ACTIVE) {
			if (this.#waiting.length === MAX_WAITING) return "deferred";
			await new Promise<void>((resume) => this.#waiting.push(resume));
		} else {
			this.#active++;
		}
		try {
			// Pending jobs keep only a lookup. Once admitted, account for the
			// original even if its line is removed during the decode.
			const bytes = source();
			if (bytes == null || bytes.size > MAX_ACTIVE_SOURCE_BYTES) return null;
			if (bytes.size > MAX_ACTIVE_SOURCE_BYTES - this.#sourceBytes) return "deferred";
			this.#sourceBytes += bytes.size;
			let png;
			try {
				png = await svgPicture(
					bytes,
					scale,
					(pixels) => current() && pixels * 4 <= MAX_RETAINED_BYTES - this.#bytes,
				);
			} finally {
				this.#sourceBytes -= bytes.size;
			}
			if (!current()) return null;
			if (png == null || png === "deferred") return png;
			const cost = png.blob.size + png.pixels * 4;
			if (cost > MAX_RETAINED_BYTES) return null;
			if (cost > MAX_RETAINED_BYTES - this.#bytes) return "deferred";
			const url = URL.createObjectURL(png.blob);
			this.#bytes += cost;
			let released = false;
			return {
				view: { url, width: png.width, height: png.height },
				release: () => {
					if (released) return;
					released = true;
					URL.revokeObjectURL(url);
					this.#bytes -= cost;
				},
			};
		} finally {
			const next = this.#waiting.shift();
			if (next == null) this.#active--;
			else next();
		}
	}
}

/** The size an SVG declares, in CSS pixels, read the way an `<img>` reads
 * it, or null when the bytes draw nothing. */
export async function svgSize(bytes: Blob): Promise<{ width: number; height: number } | null> {
	const image = await decoded(bytes);
	return image == null ? null : { width: image.naturalWidth, height: image.naturalHeight };
}

/** An SVG drawn to PNG at its declared size times `scale`, within
 * `LONGEST_SIDE`, or null when the bytes draw nothing. */
async function svgPicture(
	bytes: Blob,
	scale: number,
	fits: (pixels: number) => boolean,
): Promise<{ blob: Blob; width: number; height: number; pixels: number } | "deferred" | null> {
	const image = await decoded(bytes);
	if (image == null) return null;
	const fit = Math.min(scale, LONGEST_SIDE / Math.max(image.naturalWidth, image.naturalHeight));
	const width = Math.max(1, Math.round(image.naturalWidth * fit));
	const height = Math.max(1, Math.round(image.naturalHeight * fit));
	if (!fits(width * height)) return "deferred";
	const canvas = new OffscreenCanvas(width, height);
	const context = canvas.getContext("2d");
	if (context == null) return null;
	context.drawImage(image, 0, 0, width, height);
	return {
		blob: await canvas.convertToBlob({ type: "image/png" }),
		width: image.naturalWidth,
		height: image.naturalHeight,
		pixels: width * height,
	};
}

/** The bytes decoded as an image, or null when they are not an SVG that
 * declares a size to draw at. */
async function decoded(bytes: Blob): Promise<HTMLImageElement | null> {
	const url = URL.createObjectURL(new Blob([bytes], { type: "image/svg+xml" }));
	const image = new Image();
	image.src = url;
	try {
		await image.decode();
	} catch {
		// tolerant: bytes that do not decode are a file, which its reader
		// saves instead of seeing.
		return null;
	} finally {
		URL.revokeObjectURL(url);
	}
	return image.naturalWidth === 0 || image.naturalHeight === 0 ? null : image;
}
