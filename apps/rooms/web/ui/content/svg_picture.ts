// Drawing a posted SVG the way a posted PNG is drawn.
//
// An SVG is a document, and a document carries script, so this page never
// holds one under a URL a reader could open (`media.ts`). Decoded as an image
// it runs no script and loads nothing, so it is decoded once that way, from a
// URL revoked as soon as it has, and drawn to a PNG. What a reader sees is
// that PNG. What a reader saves is still the file's own bytes.

import { MAX_ATTACHMENT_BYTES } from "../../../lib/limits.ts";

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

interface SvgDrawing {
	source(): Blob | null;
	current(): boolean;
	viewing(): boolean;
	evicted(): void;
	readonly scale: number;
}

interface RetainedDrawing {
	readonly cost: number;
	viewing(): boolean;
	evicted(): void;
}

/** The page admits only bounded canvas work and charges both encoded and
 * decoded PNG bytes. The oldest previews yield when the budget fills. The
 * open viewer holds its preview until the reader leaves or steps away. */
export class SvgPictures {
	#active = 0;
	#bytes = 0;
	#sourceBytes = 0;
	readonly #waiting: Array<() => void> = [];
	readonly #retained = new Map<HeldSvgPicture, RetainedDrawing>();

	async draw(drawing: SvgDrawing): Promise<HeldSvgPicture | "deferred" | null> {
		if (this.#active === MAX_ACTIVE) {
			if (this.#waiting.length === MAX_WAITING) return "deferred";
			await new Promise<void>((resume) => this.#waiting.push(resume));
		} else {
			this.#active++;
		}
		try {
			// Pending jobs keep only a lookup. Once admitted, account for the
			// original even if its line is removed during the decode.
			const bytes = drawing.source();
			if (bytes == null || bytes.size > MAX_ACTIVE_SOURCE_BYTES) return null;
			if (bytes.size > MAX_ACTIVE_SOURCE_BYTES - this.#sourceBytes) return "deferred";
			this.#sourceBytes += bytes.size;
			let png;
			try {
				png = await svgPicture(bytes, drawing.scale, drawing.current);
			} finally {
				this.#sourceBytes -= bytes.size;
			}
			if (!drawing.current() || png == null) return null;
			const cost = png.blob.size + png.pixels * 4;
			if (cost > MAX_RETAINED_BYTES) return null;
			if (!this.#makeRoom(cost)) return "deferred";
			const url = URL.createObjectURL(png.blob);
			this.#bytes += cost;
			const picture: HeldSvgPicture = {
				view: { url, width: png.width, height: png.height },
				release: () => {
					if (!this.#retained.delete(picture)) return;
					this.#bytes -= cost;
					URL.revokeObjectURL(url);
				},
			};
			this.#retained.set(picture, { cost, viewing: drawing.viewing, evicted: drawing.evicted });
			return picture;
		} finally {
			const next = this.#waiting.shift();
			if (next == null) this.#active--;
			else next();
		}
	}

	touch(picture: HeldSvgPicture): boolean {
		const retained = this.#retained.get(picture);
		if (retained == null) return false;
		this.#retained.delete(picture);
		this.#retained.set(picture, retained);
		return true;
	}

	#makeRoom(cost: number): boolean {
		let needed = cost - (MAX_RETAINED_BYTES - this.#bytes);
		if (needed <= 0) return true;
		const remove: Array<[HeldSvgPicture, RetainedDrawing]> = [];
		for (const [picture, drawing] of this.#retained) {
			if (drawing.viewing()) continue;
			remove.push([picture, drawing]);
			needed -= drawing.cost;
			if (needed <= 0) break;
		}
		if (needed > 0) return false;
		for (const [picture, drawing] of remove) {
			picture.release();
			drawing.evicted();
		}
		return true;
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
	current: () => boolean,
): Promise<{ blob: Blob; width: number; height: number; pixels: number } | null> {
	const image = await decoded(bytes);
	if (image == null || !current()) return null;
	const fit = Math.min(scale, LONGEST_SIDE / Math.max(image.naturalWidth, image.naturalHeight));
	const width = Math.max(1, Math.round(image.naturalWidth * fit));
	const height = Math.max(1, Math.round(image.naturalHeight * fit));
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
