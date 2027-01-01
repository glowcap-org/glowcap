// Present an attributed archive account without acquiring archive authority.
import * as state from "../../state/all.ts";
import type { RoomsTab } from "../tab.ts";
import type { Item } from "../../state/chat/conversation.ts";
import type { ArchiveLine, ArchiveRecord } from "../../../../lib/archive/record.ts";
import {
	adoptableArchiveDigests,
	archivedLine,
	archivedWithdrawal,
	archivedWords,
	archivedWordsMatch,
} from "../../content/archive_content.ts";
import { sharedArchiveDivider, sharedArchiveStanding } from "../../../../lib/text/attached.ts";
import { type ArchivedFiles, archivedFiles, openArchivedPictures } from "./attached_files.ts";

function shortId(value: string): string {
	return value.slice(0, 8);
}

export function reconcileSharedArchive(
	tab: RoomsTab,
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
	const history = state.historyOf(tab.store, key);
	for (const group of ordered) {
		const standing = group.standings.length === 0 ? "" : sharedArchiveStanding(group.standings.join("; "));
		const divider = sharedArchiveDivider(from, shortId(group.source), shortId(group.generation), standing);
		const fresh: ArchiveLine[] = [];
		const revisions = new Map<number, Partial<Item>>();
		const shown: Parameters<typeof openArchivedPictures>[2][] = [];
		for (const record of group.lines) {
			const current = state.lineByCoordinate(history, record);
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
			const learned = adoptableArchiveDigests(current, record);
			const attachmentsChanged = learned == null;
			if (attachmentsChanged || !archivedWordsMatch(current, record)) {
				if (attachmentsChanged) held?.files.release(current.attachments ?? []);
				const attachments = attachmentsChanged ? archivedFiles(tab, record, held) : null;
				if (attachments != null) shown.push({ from: record.from, mine: current.mine === true, attachments });
				revisions.set(current.id, {
					...archivedWords(record),
					...(attachments == null ? {} : { attachments: attachments.length === 0 ? undefined : attachments }),
				});
			}
			if (learned != null) {
				for (const [index, attachment] of (current.attachments ?? []).entries()) {
					held?.files.adoptArchived(key, attachment.id, record, index, held.source);
				}
				state.updateAttachments(tab.store, key, learned);
			}
		}
		state.reviseItems(tab.store, key, revisions);
		if (
			fresh.length > 0 || standing !== "" ||
			group.lines.some((record) => state.lineByCoordinate(history, record) != null)
		) {
			const lines = fresh.map((record) => ({
				...archivedLine(record),
				mine: false,
				attachments: archivedFiles(tab, record, held),
			}));
			state.insertArchiveLines(tab.store, key, lines, divider, group);
			shown.push(...lines);
		}
		for (const line of shown) openArchivedPictures(tab, key, line, held);
	}
}
