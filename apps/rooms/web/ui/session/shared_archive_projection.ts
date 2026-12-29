// Present an attributed archive account without acquiring archive authority.
import * as store from "../store.ts";
import type { RoomsPageContext } from "../page.ts";
import type { Item } from "../conversation.ts";
import type { ArchiveLine, ArchiveRecord } from "../../../lib/archive/record.ts";
import {
	archivedAttachmentsMatch,
	archivedAttachmentViews,
	archivedLine,
	archivedWithdrawal,
	archivedWords,
	archivedWordsMatch,
} from "../archive_content.ts";
import { sharedArchiveDivider, sharedArchiveStanding } from "../../../lib/text/attached.ts";
import type { ArchivedFiles } from "./attached_files.ts";

function shortId(value: string): string {
	return value.slice(0, 8);
}

export function reconcileSharedArchive(
	page: RoomsPageContext,
	key: string,
	records: readonly ArchiveRecord[],
	from: string,
	held: ArchivedFiles | null,
): void {
	const groups = new Map<string, {
		source: string;
		generation: string;
		lines: ArchiveLine[];
		standings: string[];
	}>();
	for (const record of records) {
		const groupKey = `${record.source}\u0000${record.generation}`;
		let group = groups.get(groupKey);
		if (group === undefined) {
			group = { source: record.source, generation: record.generation, lines: [], standings: [] };
			groups.set(groupKey, group);
		}
		if (record.kind === "standing") {
			group.standings.push(`${record.nick} in ${record.room}`);
		} else {
			group.lines.push(record);
		}
	}
	const ordered = [...groups.values()];
	for (const group of ordered) group.lines.sort((a, b) => a.at - b.at || a.order - b.order);
	ordered.sort((a, b) => (a.lines[0]?.at ?? 0) - (b.lines[0]?.at ?? 0));
	const history = store.historyOf(page.projection, key);
	for (const group of ordered) {
		const standing = group.standings.length === 0 ? "" : sharedArchiveStanding(group.standings.join("; "));
		const divider = sharedArchiveDivider(from, shortId(group.source), shortId(group.generation), standing);
		const fresh: ArchiveLine[] = [];
		const revisions = new Map<number, Partial<Item>>();
		for (const record of group.lines) {
			const current = store.lineByCoordinate(history, record);
			if (record.state === "withdrawn") {
				// The account's takedown reaches a line it showed earlier; a line it
				// never showed stays unshown.
				if (current != null && current.withdrawn !== true) {
					held?.files.release(current.attachments ?? []);
					revisions.set(current.id, archivedWithdrawal(record));
				}
				continue;
			}
			if (current == null) {
				fresh.push(record);
				continue;
			}
			const attachmentsChanged = !archivedAttachmentsMatch(current, record);
			if (attachmentsChanged || !archivedWordsMatch(current, record)) {
				if (attachmentsChanged) held?.files.release(current.attachments ?? []);
				const attachments = attachmentsChanged
					? record.attachments.map((attachment, index) =>
						held == null
							? store.attachmentView(page.projection, archivedAttachmentViews([attachment])[0])
							: held.files.holdArchived(record, index, held.source)
					)
					: null;
				revisions.set(current.id, {
					...archivedWords(record),
					...(attachments == null ? {} : { attachments: attachments.length === 0 ? undefined : attachments }),
				});
			}
			if (!attachmentsChanged && held != null) {
				for (const [index, attachment] of (current.attachments ?? []).entries()) {
					held.files.adoptArchived(key, attachment.id, record, index, held.source);
				}
			}
		}
		store.reviseItems(page.projection, key, revisions);
		if (
			fresh.length > 0 || standing !== "" ||
			group.lines.some((record) => store.lineByCoordinate(history, record) != null)
		) {
			store.insertArchiveLines(
				page.projection,
				key,
				fresh.map((record) => ({
					...archivedLine(record),
					mine: false,
					attachments: held == null
						? archivedAttachmentViews(record.attachments)
						: record.attachments.map((_attachment, index) =>
							held.files.holdArchived(record, index, held.source)
						),
				})),
				divider,
				group,
			);
		}
	}
}
