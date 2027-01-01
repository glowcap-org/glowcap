// Media in messages: the record a posted file rides on, as every rooms peer
// reads it. A room hosts its files and a direct message's sender hosts theirs.
// Both use the same record, so presentation code sees one file contract.

import { type Argument, Ref } from "@glowcap/runtime";
import { ATTACHMENT_RECORD_SPAN, MAX_IMAGE_DIM, MAX_MESSAGE_FILES } from "./generated/application_data.ts";
import { attachmentRefusal } from "./limits.ts";

/** One attachment as a member sees it: what the file is, and the live
 * capability its bytes come from. */
export interface Attachment {
	name: string;
	mime: string;
	size: number;
	blob: Ref;
	/** The picture's pixel size, zero when it is not a picture or nobody
	 * measured it. A reader uses it to leave the right space before the bytes
	 * arrive. Nothing depends on it being true. */
	width: number;
	height: number;
}

/** A file a sender is posting: its description and its bytes. */
export interface AttachmentSource {
	name: string;
	mime: string;
	/** Existing callers may own bytes already. Browser files provide a bounded
	 * reader instead, so selecting a file does not duplicate it in memory. */
	bytes?: Uint8Array;
	size?: number;
	read?: (offset: number, length: number) => Promise<Uint8Array>;
	width?: number;
	height?: number;
}

export function attachmentCapabilities(attachments: readonly Attachment[]): Set<Ref> {
	const capabilities = new Set<Ref>();
	for (const attachment of attachments) capabilities.add(attachment.blob);
	return capabilities;
}

/** Where an attachment record normally sits in a room line's arguments: after
 * the sender and the caption, at the same place a presence change would be. */
const ROOM_RECORD_AT = 2;

/** Read the file records a message carries, one after another from `recordAt`,
 * each `"file", name, mime, size, blob, width, height`. Empty for an ordinary
 * line. A record that does not read ends the walk, because the rest of the
 * line can no longer be trusted to be what it claims. */
export function readAttachments(args: Argument[], recordAt = ROOM_RECORD_AT): Attachment[] {
	const out: Attachment[] = [];
	for (let at = recordAt; args[at] === "file"; at += ATTACHMENT_RECORD_SPAN) {
		// Stop at the cap and do not throw. This walks a message a peer or room
		// controls, and a throw here escapes the receive turn and erases the
		// whole message, which is worse than showing the first files, as a
		// malformed record below already does. Bound on receive, one way.
		if (out.length === MAX_MESSAGE_FILES) break;
		const record = readAttachmentRecord(args, at);
		if (record === null) break;
		out.push(record);
	}
	return out;
}

/** Parse exactly one attachment record, or null when it does not read. */
function readAttachmentRecord(args: Argument[], at: number): Attachment | null {
	if (args[at] !== "file") return null;
	const name = args[at + 1];
	const mime = args[at + 2];
	const size = args[at + 3];
	const blob = args[at + 4];
	if (typeof name !== "string" || typeof mime !== "string" || typeof size !== "bigint") return null;
	if (attachmentRefusal(name, mime, Number(size)) !== null) return null;
	if (!(blob instanceof Ref)) return null;
	return {
		name,
		mime,
		size: Number(size),
		blob,
		width: pixelCount(args[at + 5]),
		height: pixelCount(args[at + 6]),
	};
}

/** One declared pixel dimension, or zero for anything that is not a sane one.
 * Unknown and nonsense read the same here: both mean the reader has no space
 * to reserve, which is a layout decision and not a refusal. */
function pixelCount(value: Argument | undefined): number {
	if (typeof value !== "bigint" || value <= 0n || value > BigInt(MAX_IMAGE_DIM)) return 0;
	return Number(value);
}
