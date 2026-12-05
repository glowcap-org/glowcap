// One archive record: what a recorder writes down, and the validator every
// form of it answers to. The wire row the archive verbs carry (`protocol.ts`)
// and the document the Rust runtime writes (`record_document.ts`) are two
// forms of the record defined here, and both read through
// `parseArchiveRecord`, so a field is bounded in one place.
//
// Nothing here touches a session. The page's bundle reads records off its
// runtime through this module, and a runtime import would drag the binding in
// with it.

import type { Argument } from "@glowcap/runtime";
import {
	MAX_ARCHIVE_CONTEXT_BYTES,
	MAX_ARCHIVE_CONVERSATION_BYTES,
	MAX_ARCHIVE_FILING_BYTES,
	MAX_ARCHIVE_ID_BYTES,
	MAX_LINE_LINKS,
	MAX_LINE_LINKS_BYTES,
	MAX_LINK_PREVIEW_URL_BYTES,
	MAX_LINK_PREVIEWS,
	MAX_SUBJECT_LINK,
	MAX_WORD_BYTES,
} from "../application_data.ts";
import { MAX_LINE, nickRefusal, utf8Fits } from "../limits.ts";
import type { ArchiveConversationKind } from "./scope.ts";
import { subjectLinkShaped } from "../room/subject.ts";
import { DIRECT_SESSION_PLACE } from "../room/thread_line.ts";
import { filingText, type LineFiling, parseFilingText } from "./record_filing.ts";
import { type ArchivedAttachment, archivedAttachmentRows, parseArchivedAttachments } from "./record_attachments.ts";

/** Opaque recorder coordinates are small labels that carry no authority, so
 * `MAX_ARCHIVE_ID_BYTES` is small. Directory locators and contextual
 * conversation labels are data from another peer, bounded by
 * `MAX_ARCHIVE_CONTEXT_BYTES` independently of the much smaller room
 * vocabulary. */
export { MAX_ARCHIVE_CONTEXT_BYTES, MAX_ARCHIVE_CONVERSATION_BYTES, MAX_ARCHIVE_ID_BYTES };

export type ArchiveLineState = "present" | "edited" | "withdrawn";

export interface ArchiveCoordinates {
	/** Opaque stable identity created by this recorder. It is not a person ID. */
	readonly source: string;
	/** Opaque identity for one live conversation as this recorder saw it. */
	readonly generation: string;
	/** Opaque identity for this record inside the generation. */
	readonly id: string;
}

/** Where the recorder stood: enough to offer a returning reader the same
 * place again, without claiming that its names still have the same holders. */
export interface ArchiveStanding extends ArchiveCoordinates {
	readonly kind: "standing";
	readonly directory: string;
	readonly room: string;
	readonly nick: string;
	readonly at: number;
}

/** One line as this recorder saw it. File metadata preserves the message's
 * shape, and byte storage remains separate capability authority. */
export interface ArchiveLine extends ArchiveCoordinates, LineFiling {
	readonly kind: "line";
	readonly conversationKind: ArchiveConversationKind;
	readonly directory: string;
	readonly conversation: string;
	readonly from: string;
	readonly text: string;
	readonly mine: boolean;
	/** Time this line first entered the recorder. Later mutations keep it. */
	readonly at: number;
	/** Positive monotone position assigned by the live conversation generation.
	 * Coordinates remain identity-only. */
	readonly order: number;
	readonly state: ArchiveLineState;
	/** The exact link-preview subset the author kept for this line. */
	readonly previewUrls: readonly string[];
	/** The kind and link of each live object the line links, as its poster
	 * gave them. A withdrawn line has none. */
	readonly links: readonly LineLink[];
	readonly attachments: readonly ArchivedAttachment[];
}

export type ArchiveRecord = ArchiveStanding | ArchiveLine;

export function boundedString(raw: unknown, what: string, maxBytes: number, empty = false): string {
	if (typeof raw !== "string") throw new Error(`${what} must be text`);
	if (!empty && raw.length === 0) throw new Error(`${what} may not be empty`);
	if (!utf8Fits(raw, maxBytes)) throw new Error(`${what} is too long`);
	return raw;
}

export function opaqueId(raw: unknown, what: string): string {
	const value = boundedString(raw, what, MAX_ARCHIVE_ID_BYTES);
	// These are coordinates, never display text. Excluding controls (the C0 and
	// C1 ranges, delete included) makes their accidental appearance in logs
	// unambiguous and keeps composite keys safe.
	if (/\p{Cc}/u.test(value)) throw new Error(`${what} contains a control character`);
	return value;
}

export function parseArchiveCoordinates(source: unknown, generation: unknown, id: unknown): ArchiveCoordinates {
	return {
		source: opaqueId(source, "archive source"),
		generation: opaqueId(generation, "archive generation"),
		id: opaqueId(id, "archive record id"),
	};
}

function archiveName(raw: unknown, what: string): string {
	if (typeof raw !== "string") throw new Error(`${what} must be text`);
	const refusal = nickRefusal(raw);
	if (refusal !== null) throw new Error(`${what}: ${refusal}`);
	return raw;
}

function timestamp(raw: unknown): number {
	if (typeof raw !== "bigint" || raw < 0n || raw > BigInt(Number.MAX_SAFE_INTEGER)) {
		throw new Error("archive time must be a non-negative safe integer");
	}
	return Number(raw);
}

function conversationOrder(raw: unknown): number {
	if (typeof raw !== "bigint" || raw < 1n || raw > BigInt(Number.MAX_SAFE_INTEGER)) {
		throw new Error("archive line order must be a positive safe integer");
	}
	return Number(raw);
}

function readCommon(raw: readonly unknown[]): ArchiveCoordinates {
	return parseArchiveCoordinates(raw[1], raw[2], raw[3]);
}

function parseArchivePreviewUrls(raw: unknown): string[] {
	if (!Array.isArray(raw) || raw.length > MAX_LINK_PREVIEWS) {
		throw new Error(`an archive line may carry at most ${MAX_LINK_PREVIEWS} link previews`);
	}
	const urls = raw.map((url) => boundedString(url, "archive link preview", MAX_LINK_PREVIEW_URL_BYTES));
	if (new Set(urls).size !== urls.length) throw new Error("an archive line repeats a link preview");
	return urls;
}

/** One link a line carries: the word for the kind of object and its
 * `ocapn://` sturdyref, exactly as the line's poster gave them. */
export type LineLink = readonly [kind: string, link: string];

/** A line row's links value, when the line has links: JSON text holding a
 * list of kind and link pairs within the same bounds as the Rust reader. */
function parseArchiveLinks(raw: unknown): LineLink[] {
	if (typeof raw !== "string") throw new Error("archive line links must be text");
	if (!utf8Fits(raw, MAX_LINE_LINKS_BYTES)) throw new Error("archive line links are too long");
	let parsed: unknown;
	try {
		parsed = JSON.parse(raw);
	} catch {
		throw new Error("archive line links are not a list of kinds and links");
	}
	if (!Array.isArray(parsed) || parsed.length === 0 || parsed.length > MAX_LINE_LINKS) {
		throw new Error(`an archive line carries one to ${MAX_LINE_LINKS} links when it carries any`);
	}
	const seen = new Set<string>();
	return parsed.map((pair) => {
		if (!Array.isArray(pair) || pair.length !== 2) {
			throw new Error("an archive line link is a kind and a link");
		}
		const kind = boundedString(pair[0], "archive link kind", MAX_WORD_BYTES);
		const link = boundedString(pair[1], "archive link", MAX_SUBJECT_LINK);
		if (!/^[a-z]/.test(kind) || /[^a-z0-9-]/.test(kind) || !subjectLinkShaped(link)) {
			throw new Error("an archive line link needs a kind word and a share link");
		}
		if (seen.has(link)) throw new Error("an archive line cannot repeat a link");
		seen.add(link);
		return [kind, link];
	});
}

/** Decode and validate the exact passable record tuple accepted by `put`. */
export function parseArchiveRecord(raw: unknown): ArchiveRecord {
	if (!Array.isArray(raw)) throw new Error("archive put needs one record row");
	if (raw[0] === "standing") {
		if (raw.length !== 8) throw new Error("an archive standing row has the wrong shape");
		return {
			kind: "standing",
			...readCommon(raw),
			directory: boundedString(raw[4], "archive directory", MAX_ARCHIVE_CONTEXT_BYTES),
			room: boundedString(raw[5], "archive room", MAX_ARCHIVE_CONVERSATION_BYTES),
			nick: archiveName(raw[6], "archive nickname"),
			at: timestamp(raw[7]),
		};
	}
	if (raw[0] === "line") {
		if (raw.length < 14 || raw.length > 17) throw new Error("an archive line row has the wrong shape");
		const conversationKind = raw[4];
		if (conversationKind !== "room" && conversationKind !== "direct") {
			throw new Error("an archive line needs a conversation kind");
		}
		const state = raw[12];
		if (state !== "present" && state !== "edited" && state !== "withdrawn") {
			throw new Error("an archive line needs a state");
		}
		const text = boundedString(raw[8], "archive line", MAX_LINE, true);
		if (state === "withdrawn" && text !== "") throw new Error("a withdrawn archive line must erase its text");
		if (typeof raw[9] !== "boolean") throw new Error("an archive line needs its local direction");
		const attachments = parseArchivedAttachments(raw[13]);
		const previewUrls = raw.length >= 15 ? parseArchivePreviewUrls(raw[14]) : [];
		// The links slot is null when only the filing follows it.
		if (raw.length === 16 && raw[15] === null) {
			throw new Error("an archive line row writes null links only before a filing");
		}
		const links = raw.length >= 16 && raw[15] !== null ? parseArchiveLinks(raw[15]) : [];
		const filing = raw.length === 17 ? parseFilingText(raw[16], MAX_ARCHIVE_FILING_BYTES) : {};
		if (
			(conversationKind === "direct" && filing.place != null && filing.place.kind !== DIRECT_SESSION_PLACE) ||
			(conversationKind === "room" && (filing.number != null || filing.place?.kind === DIRECT_SESSION_PLACE)) ||
			(state === "withdrawn" && filing.act != null)
		) throw new Error("an archive line files where its conversation cannot");
		if (state === "withdrawn" && attachments.length > 0) {
			throw new Error("a withdrawn archive line must erase its attachment metadata");
		}
		if (state === "withdrawn" && previewUrls.length > 0) {
			throw new Error("a withdrawn archive line must erase its link previews");
		}
		if (state === "withdrawn" && links.length > 0) {
			throw new Error("a withdrawn archive line must erase its links");
		}
		return {
			kind: "line",
			...readCommon(raw),
			conversationKind,
			directory: boundedString(raw[5], "archive directory", MAX_ARCHIVE_CONTEXT_BYTES),
			conversation: boundedString(raw[6], "archive conversation", MAX_ARCHIVE_CONVERSATION_BYTES),
			from: archiveName(raw[7], "archive sender"),
			text,
			mine: raw[9],
			at: timestamp(raw[10]),
			order: conversationOrder(raw[11]),
			state,
			previewUrls,
			links,
			...filing,
			attachments,
		};
	}
	throw new Error("archive record kind is unknown");
}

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
