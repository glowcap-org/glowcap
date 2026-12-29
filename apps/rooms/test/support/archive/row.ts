// The archive's wire row for a record, as a peer that files one writes it. The
// page only reads rows, through `parseArchiveRecord`.

import type { Argument } from "@glowcap/runtime";
import type { ArchiveRecord } from "../../../lib/archive/record.ts";
import type { ArchivedAttachment } from "../../../lib/archive/record_attachments.ts";
import { filingText } from "../../../lib/archive/record_filing.ts";

/** Encode one record without its storage-owned revision. */
export function archiveRecordRow(record: ArchiveRecord): Argument[] {
	if (record.kind === "standing") {
		return [
			"standing",
			record.source,
			record.generation,
			record.id,
			record.directory,
			record.room,
			record.nick,
			BigInt(record.at),
		];
	}
	const row: Argument[] = [
		"line",
		record.source,
		record.generation,
		record.id,
		record.conversationKind,
		record.directory,
		record.conversation,
		record.from,
		record.text,
		record.mine,
		BigInt(record.at),
		BigInt(record.order),
		record.state,
		archivedAttachmentRows(record.attachments),
		[...record.previewUrls],
	];
	const filing = filingText(record);
	if (record.links.length > 0) row.push(JSON.stringify(record.links));
	else if (filing != null) row.push(null);
	if (filing != null) row.push(filing);
	return row;
}

function archivedAttachmentRows(attachments: readonly ArchivedAttachment[]): Argument[] {
	return attachments.map((attachment) => [
		attachment.name,
		attachment.mime,
		BigInt(attachment.size),
		BigInt(attachment.width),
		BigInt(attachment.height),
		attachment.blob,
	]);
}
