// Pure projection and comparison of archived line content.

import type { ArchiveLine, LineLink } from "../../../lib/archive/record.ts";
import type { ArchivedAttachment } from "../../../lib/archive/record_attachments.ts";
import { filingOf } from "../../../lib/archive/record_filing.ts";
import { type AttachmentView, type Item, keptLinks } from "../rooms/conversation.ts";

import { archivedBytesUnavailable } from "../../../lib/text/attached.ts";

/** Compare the retained preview order, treating an absent list as empty. */
function archivedPreviewsMatch(current: readonly string[] | undefined, next: readonly string[]): boolean {
	return (current?.length ?? 0) === next.length && next.every((url, index) => current?.[index] === url);
}

/** Compare the retained links in order, treating an absent list as empty. */
function archivedLinksMatch(current: readonly LineLink[] | undefined, next: readonly LineLink[]): boolean {
	const held = current ?? [];
	return held.length === next.length &&
		next.every(([kind, link], index) => held[index][0] === kind && held[index][1] === link);
}

/** Whether a kept line reads as edited: its words or its files changed. */
const readsEdited = (record: ArchiveLine): boolean => record.state === "edited" || record.state === "refiled";

/** Whether a drawn line already says what its archive record says, its files
 * aside. */
export function archivedWordsMatch(item: Extract<Item, { kind: "chat" }>, record: ArchiveLine): boolean {
	return item.from === record.from && item.at === record.at && item.order === record.order &&
		item.text === record.text && archivedPreviewsMatch(item.previewUrls, record.previewUrls) &&
		archivedLinksMatch(item.links, record.links) && (item.edited === true) === readsEdited(record) &&
		item.withdrawn !== true;
}

/** A new line as its archive record gives it. Whose it is and its files belong
 * to the archive it was read from. */
export function archivedLine(record: ArchiveLine) {
	return {
		from: record.from,
		text: record.text,
		at: record.at,
		order: record.order,
		history: { source: record.source, generation: record.generation, id: record.id },
		edited: readsEdited(record),
		previewUrls: record.previewUrls,
		links: record.links,
		...filingOf(record),
	};
}

/** What a drawn line takes from its archive record, its files aside. */
export function archivedWords(record: ArchiveLine): Partial<Item> {
	return {
		from: record.from,
		at: record.at,
		order: record.order,
		text: record.text,
		edited: readsEdited(record),
		withdrawn: false,
		previewUrls: record.previewUrls.length === 0 ? undefined : record.previewUrls,
		links: keptLinks(record.links),
	};
}

/** What is left of a drawn line whose archive record was withdrawn. */
export function archivedWithdrawal(record: ArchiveLine): Partial<Item> {
	return {
		at: record.at,
		text: "",
		withdrawn: true,
		previewUrls: undefined,
		links: undefined,
		attachments: undefined,
	};
}

/** Project durable metadata as an explicitly unavailable attachment. The
 * message keeps its original shape without offering a download that no
 * capability can answer. */
export function archivedAttachmentViews(
	attachments: readonly ArchivedAttachment[],
): Omit<AttachmentView, "id">[] {
	return attachments.map(({ blob, ...attachment }) => ({
		...attachment,
		...(blob == null ? {} : { archiveDigest: blob }),
		lost: true,
		error: archivedBytesUnavailable,
	}));
}

/** Whether a drawn line's attachments and an archive record's agree. The one
 * comparison both archive reconciliations (attached session and shared
 * account) run before paying a custody replacement. */
export function archivedAttachmentsMatch(
	item: Extract<Item, { kind: "chat" }>,
	record: ArchiveLine,
): boolean {
	const current = item.attachments ?? [];
	return current.length === record.attachments.length && record.attachments.every((attachment, index) => {
		const existing = current[index];
		return existing != null && existing.name === attachment.name && existing.mime === attachment.mime &&
			existing.size === attachment.size && (existing.width ?? 0) === attachment.width &&
			(existing.height ?? 0) === attachment.height && existing.archiveDigest === (attachment.blob ?? undefined);
	});
}

/** Learn archive content identity without replacing live transfer or display
 * custody. A known conflicting digest is a real replacement. A lost view has
 * no custody to preserve and must likewise be rematerialized if durable bytes
 * later appear. */
export function adoptableArchiveDigests(
	item: Extract<Item, { kind: "chat" }>,
	record: ArchiveLine,
): ReadonlyMap<number, { archiveDigest: string }> | null {
	const current = item.attachments ?? [];
	if (current.length !== record.attachments.length) return null;
	const updates = new Map<number, { archiveDigest: string }>();
	for (const [index, attachment] of record.attachments.entries()) {
		const existing = current[index];
		if (
			existing == null || existing.name !== attachment.name || existing.mime !== attachment.mime ||
			existing.size !== attachment.size || (existing.width ?? 0) !== attachment.width ||
			(existing.height ?? 0) !== attachment.height
		) return null;
		if (existing.archiveDigest != null && existing.archiveDigest !== attachment.blob) return null;
		if (existing.archiveDigest == null && attachment.blob != null) {
			if (existing.lost === true) return null;
			updates.set(existing.id, { archiveDigest: attachment.blob });
		}
	}
	return updates;
}
