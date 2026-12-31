import type { Attachment } from "../../../lib/attachment.ts";
type FileData = Uint8Array | import("../../../../../zig-out/wasm/rooms/rooms_browser.js").RoomsBrowserFileView;
// Live attachment capabilities projected from a durable Rooms session.

import * as store from "../store.ts";
import { archivedAttachmentViews } from "../content/archive_content.ts";
import { blobOf } from "../content/blob.ts";
import { fetchesOnArrival, isSvg } from "../content/media.ts";
import { type HeldSvgPicture, SvgPictures } from "../content/svg_picture.ts";
import { type AttachmentView, type Item, silencedFrom, type ViewerDirection } from "../rooms/conversation.ts";
import type { RoomsPageContext } from "../page.ts";

import { settleViewCleanup } from "./cleanup.ts";
import type { PageProjection } from "../store/projection.ts";

import type { ArchiveLine } from "../../../lib/archive/record.ts";
import { refusalText } from "../../../lib/text/failure.ts";
export interface HeldFile {
	readonly mime: string;
	readonly durable: boolean;
	/** Whether the link this file is read over was replaced, so it answers no more. */
	readonly ended?: () => boolean;
	fetch(onProgress: (got: number) => void): Promise<FileData>;
	release(): void;
}

import { svgPreviewName } from "../../../lib/text/page.ts";
import { archivedBytesUnavailable, earlierConnectionBytesUnavailable } from "../../../lib/text/attached.ts";

export interface FileDescription {
	name: string;
	mime: string;
	size: number;
	width: number;
	height: number;
}
export interface FileSources<F extends FileDescription> {
	fetchAttachment(file: F, progress: (got: number) => void, signal: AbortSignal): Promise<FileData>;
	releaseAttachment(file: F): void;
}
/** What a history read shows its files with: the page's file owner, and where
 * one archived record's bytes come from. */
export interface ArchivedFiles {
	readonly files: Pick<AttachedSessionFiles<FileDescription>, "holdArchived" | "adoptArchived" | "release" | "open">;
	readonly source: (record: ArchiveLine, index: number) => HeldFile | null;
}
/** The files of one archived line, ready to draw. Without a source for their
 * bytes each says it can't be opened. */
export function archivedFiles(
	page: Pick<RoomsPageContext, "projection">,
	record: ArchiveLine,
	held: ArchivedFiles | null,
): AttachmentView[] {
	return held == null
		? archivedAttachmentViews(record.attachments).map((view) => store.attachmentView(page.projection, view))
		: record.attachments.map((_attachment, index) => held.files.holdArchived(record, index, held.source));
}
/** Fetch the pictures of a line history just showed, the ones a live line
 * would fetch on arrival. The line has to be in the log already. */
export function openArchivedPictures(
	page: Pick<RoomsPageContext, "projection">,
	key: string,
	line: { readonly from: string; readonly mine: boolean; readonly attachments: readonly AttachmentView[] },
	held: ArchivedFiles | null,
): void {
	if (held == null) return;
	const silenced = silencedFrom(line.from, line.mine, page.projection.get().ignored);
	for (const attachment of line.attachments) {
		if (attachment.lost !== true && fetchesOnArrival(attachment, silenced)) held.files.open(key, attachment.id);
	}
}
export class AttachedSessionFiles<F extends FileDescription = Attachment> {
	readonly #controller: FileSources<F>;
	readonly #projection: PageProjection;
	readonly #stopLineCustody: () => void;
	readonly #files = new Map<number, HeldFile>();
	readonly #urls = new Map<number, HeldDisplay>();
	readonly #pictures = new SvgPictures();
	readonly #transfers = new Map<number, symbol>();
	readonly #progress = new Map<number, { key: string; attempt: symbol; got: number }>();
	#frame: number | null = null;

	constructor(controller: FileSources<F>, projection: PageProjection) {
		this.#controller = controller;
		this.#projection = projection;
		this.#stopLineCustody = this.#projection.onLinesDropped((_key: string, lines: readonly Item[]) => {
			for (const line of lines) {
				if (line.kind === "chat") this.release(line.attachments ?? []);
			}
		});
	}

	retains(id: number): boolean {
		return this.#files.has(id);
	}
	hold(attachment: F, unavailable?: string): AttachmentView {
		const view = store.attachmentView(this.#projection, {
			name: attachment.name,
			mime: attachment.mime,
			size: attachment.size,
			width: attachment.width,
			height: attachment.height,
			...(unavailable == null ? {} : { lost: true, error: unavailable }),
		});
		if (unavailable != null) {
			this.releaseIncoming([attachment]);
			return view;
		}
		const stop = new AbortController();
		this.#files.set(view.id, {
			mime: attachment.mime,
			durable: false,
			fetch: (onProgress) => this.#controller.fetchAttachment(attachment, onProgress, stop.signal),
			release: () => {
				stop.abort();
				this.#controller.releaseAttachment(attachment);
			},
		});
		return view;
	}

	holdArchived(
		record: ArchiveLine,
		index: number,
		source: ArchivedFiles["source"],
	): AttachmentView {
		const attachment = record.attachments[index];
		const view = store.attachmentView(this.#projection, {
			name: attachment.name,
			mime: attachment.mime,
			size: attachment.size,
			width: attachment.width,
			height: attachment.height,
			...(attachment.blob == null ? { lost: true, error: archivedBytesUnavailable } : {}),
			...(attachment.blob == null ? {} : { archiveDigest: attachment.blob }),
		});
		const file = source(record, index);
		if (file != null) this.#files.set(view.id, file);
		return view;
	}

	/** Move an existing view from its live occurrence, or from an archive reader
	 * whose link ended, to the archive's durable byte source. One the archive
	 * holds no bytes for keeps the source it has. Presentation
	 * identity and any settled object URL stay put. An in-flight automatic fetch
	 * resumes against the durable source instead of leaving its original intent
	 * stranded on an aborted occurrence. */
	adoptArchived(
		key: string,
		id: number,
		record: ArchiveLine,
		index: number,
		source: ArchivedFiles["source"],
	): void {
		if (record.attachments[index].blob == null) return;
		const prior = this.#files.get(id);
		if (this.#urls.has(id) || (prior?.durable && !prior.ended?.())) return;
		const durable = source(record, index);
		if (durable == null) return;
		const transferring = this.#transfers.has(id);
		if (prior != null) {
			settleViewCleanup(this.#projection, "attached file capability release failed", prior.release);
		}
		this.#files.set(id, durable);
		if (!transferring) return;
		this.#transfers.delete(id);
		this.#progress.delete(id);
		store.updateAttachment(this.#projection, key, id, { got: undefined, error: undefined });
		this.open(key, id);
	}

	release(views: readonly AttachmentView[]): void {
		for (const view of views) this.#release(view.id);
	}

	releaseIncoming(attachments: readonly F[]): void {
		for (const attachment of attachments) {
			settleViewCleanup(
				this.#projection,
				"attached file capability release failed",
				() => this.#controller.releaseAttachment(attachment),
			);
		}
	}

	/** Retire live attachment references when their attached transport is replaced.
	 * A loaded object URL is independent of the transport and may keep rendering.
	 * Only views whose bytes still come from the dead session become lost. */
	markLost(reason: string, directory?: string): void {
		if (this.#frame != null) cancelAnimationFrame(this.#frame);
		this.#frame = null;
		this.#progress.clear();
		for (const id of [...this.#files.keys()]) {
			if (this.#files.get(id)?.durable === true) continue;
			if (directory != null && !this.#attachmentIsOn(id, directory)) continue;
			this.#markViewLost(id, reason);
			this.#release(id);
		}
	}

	open(key: string, id: number): void {
		const item = store.historyOf(this.#projection, key).find((row) =>
			row.kind === "chat" && row.attachments?.some((attachment) => attachment.id === id)
		);
		const view = item?.kind === "chat" ? item.attachments?.find((attachment) => attachment.id === id) : undefined;
		const picture = this.#urls.get(id)?.picture;
		if (picture != null) this.#pictures.touch(picture);
		if (view?.preview === "deferred" && this.#urls.has(id)) {
			store.updateAttachment(this.#projection, key, id, { preview: "pending" });
			void this.#drawPreview(key, id);
			return;
		}
		const file = this.#files.get(id);
		if (view == null || view.url != null || view.got != null || view.lost === true) return;
		// The view can outlive the transport capability that supplied its bytes.
		// A press is still an intent and must settle visibly rather than becoming a
		// silent no-op merely because connection cleanup won the race.
		if (file == null) {
			store.updateAttachment(this.#projection, key, id, {
				error: earlierConnectionBytesUnavailable,
				lost: true,
			});
			return;
		}
		const attempt = Symbol();
		this.#transfers.set(id, attempt);
		store.updateAttachment(this.#projection, key, id, { got: 0, error: undefined });
		const current = () => this.#files.get(id) === file && this.#transfers.get(id) === attempt;
		void file.fetch((got) => this.#noteProgress(key, id, attempt, got))
			.then((bytes) => {
				if (!current()) {
					settleViewCleanup(
						this.#projection,
						"attached file display release failed",
						() => releaseData(bytes),
					);
					return;
				}
				let display: HeldDisplay;
				try {
					display = captureDisplay(bytes, file.mime);
				} catch (error) {
					settleViewCleanup(
						this.#projection,
						"attached file display release failed",
						() => releaseData(bytes),
					);
					throw error;
				}
				this.#transfers.delete(id);
				this.#files.delete(id);
				this.#urls.set(id, display);
				this.#progress.delete(id);
				settleViewCleanup(this.#projection, "attached file capability release failed", file.release);
				const preview = isSvg(file.mime);
				store.updateAttachment(this.#projection, key, id, {
					got: undefined,
					error: undefined,
					url: display.url,
					preview: preview ? "pending" : undefined,
				});
				if (preview) void this.#drawPreview(key, id);
			})
			.catch((error) => {
				if (!current()) return;
				this.#transfers.delete(id);
				this.#progress.delete(id);
				store.updateAttachment(this.#projection, key, id, {
					got: undefined,
					error: refusalText(error),
				});
			});
	}

	async #drawPreview(key: string, id: number): Promise<void> {
		let picture: HeldSvgPicture | "deferred" | null = null;
		try {
			picture = await this.#pictures.draw({
				source: () => this.#urls.get(id)?.blob ?? null,
				scale: devicePixelRatio,
				current: () => this.#urls.has(id),
				viewing: () => this.#projection.get().viewing?.id === id,
				evicted: () => {
					const display = this.#urls.get(id);
					if (display == null) return;
					display.picture = undefined;
					store.updateAttachment(this.#projection, key, id, { preview: "deferred", picture: undefined });
				},
			});
		} catch (error) {
			store.noteTrouble(this.#projection, svgPreviewName, refusalText(error));
		}
		// Another encode can settle before this continuation gets its turn.
		if (picture != null && picture !== "deferred" && !this.#pictures.touch(picture)) picture = "deferred";
		const ready = picture === "deferred" ? undefined : picture ?? undefined;
		const display = this.#urls.get(id);
		if (display == null) {
			ready?.release();
			return;
		}
		display.picture = ready;
		store.updateAttachment(this.#projection, key, id, {
			preview: picture === "deferred" ? "deferred" : undefined,
			picture: ready?.view,
		});
	}

	openViewer(key: string, id: number): void {
		store.openViewer(this.#projection, key, id);
		this.open(key, id);
	}

	stepViewer(direction: ViewerDirection): void {
		const key = this.#projection.get().viewing?.key;
		const file = store.stepViewer(this.#projection, direction);
		if (key != null && file != null) this.open(key, file.id);
	}

	close(): void {
		this.#stopLineCustody();
		if (this.#frame != null) cancelAnimationFrame(this.#frame);
		this.#frame = null;
		this.#progress.clear();
		for (const id of [...this.#files.keys()]) this.#release(id);
		for (const id of [...this.#urls.keys()]) this.#release(id);
	}

	#noteProgress(key: string, id: number, attempt: symbol, got: number): void {
		if (this.#transfers.get(id) !== attempt) return;
		this.#progress.set(id, { key, attempt, got });
		if (this.#frame != null) return;
		this.#frame = requestAnimationFrame(() => {
			this.#frame = null;
			for (const [file, progress] of this.#progress) {
				if (this.#transfers.get(file) !== progress.attempt) continue;
				store.updateAttachment(this.#projection, progress.key, file, { got: progress.got });
			}
			this.#progress.clear();
		});
	}

	#release(id: number): void {
		const file = this.#files.get(id);
		if (file != null) {
			this.#files.delete(id);
			settleViewCleanup(this.#projection, "attached file capability release failed", file.release);
		}
		const url = this.#urls.get(id);
		if (url != null) {
			this.#urls.delete(id);
			settleViewCleanup(this.#projection, "attached file display release failed", () => {
				try {
					url.picture?.release();
				} finally {
					url.release();
				}
			});
		}
		this.#progress.delete(id);
		this.#transfers.delete(id);
	}

	#attachmentIsOn(id: number, directory: string): boolean {
		for (const conversation of this.#projection.get().convs.values()) {
			if (conversation.dir !== directory) continue;
			if (
				store.historyOf(this.#projection, conversation.key).some((item) =>
					item.kind === "chat" && item.attachments?.some((attachment) => attachment.id === id)
				)
			) return true;
		}
		return false;
	}

	#markViewLost(id: number, reason: string): void {
		for (const conversation of this.#projection.get().convs.values()) {
			if (
				!store.historyOf(this.#projection, conversation.key).some((item) =>
					item.kind === "chat" && item.attachments?.some((attachment) => attachment.id === id)
				)
			) continue;
			store.updateAttachment(this.#projection, conversation.key, id, {
				got: undefined,
				error: reason,
				lost: true,
			});
		}
	}
}

function releaseData(data: FileData): void {
	if (!(data instanceof Uint8Array)) {
		try {
			data.release();
		} finally {
			data.free();
		}
	}
}
interface HeldDisplay {
	readonly blob: Blob;
	readonly url: string;
	picture?: HeldSvgPicture;
	release(): void;
}

/** Capture the original before starting optional display work. The returned
 * URL can be saved even if rendering fails or the line's source disconnects. */
function captureDisplay(data: FileData, mime: string): HeldDisplay {
	return data instanceof Uint8Array
		? heldUrl(blobOf(data, mime))
		: { blob: data.blob, url: data.url, release: () => releaseData(data) };
}

/** A URL for bytes this page holds, revoked by its release. */
function heldUrl(blob: Blob): { blob: Blob; url: string; release(): void } {
	const url = URL.createObjectURL(blob);
	return { blob, url, release: () => URL.revokeObjectURL(url) };
}
