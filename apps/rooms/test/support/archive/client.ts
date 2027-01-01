// The session side of the archive protocol (ADR-0044), as a floor-only
// client: put, read, narrow, attachments and independently revocable shares.
// The page reads its archive through the Rust session, so this client exists
// to prove the archive object and the deployable peer answer baseline OCapN
// that any binding can call, and it lives with the tests that make that claim.

import type { Argument, Ref, Session } from "@glowcap/runtime";
import { ask, askRef } from "../../../lib/peer/ask.ts";
import type { Attachment, AttachmentSource } from "../../../lib/attachment.ts";
import { sendWithAttachments } from "./files.ts";
import {
	MAX_ARCHIVE_CONTEXT_BYTES,
	MAX_ARCHIVE_CONVERSATION_BYTES,
	MAX_ARCHIVE_READ,
} from "../../../lib/generated/application_data.ts";
import type { ArchiveDurableShareView } from "../../../lib/archive/share.ts";
import {
	type ArchiveLine,
	type ArchiveRecord,
	boundedString,
	opaqueId,
	parseArchiveRecord,
} from "../../../lib/archive/record.ts";
import { archiveRecordRow } from "./row.ts";
import type { ArchiveFilter } from "../../../lib/archive/share.ts";
import { parseRoomsSturdyref } from "../../../lib/peer/locator.ts";

export const ALL_ARCHIVE_RECORDS: ArchiveFilter = {
	source: null,
	generation: null,
	kind: null,
	conversationKind: null,
	directory: null,
	conversation: null,
	digest: null,
};

interface RevisedArchiveRecord {
	readonly revision: number;
	readonly record: ArchiveRecord;
}

interface ArchivePage {
	/** Resume strictly after this revision. */
	readonly next: number;
	readonly more: boolean;
	readonly records: RevisedArchiveRecord[];
}

function archiveMatches(record: ArchiveRecord, filter: ArchiveFilter): boolean {
	return (filter.source === null || record.source === filter.source) &&
		(filter.generation === null || record.generation === filter.generation) &&
		(filter.kind === null || record.kind === filter.kind) &&
		(filter.conversationKind === null ||
			(record.kind === "line" && record.conversationKind === filter.conversationKind)) &&
		(filter.directory === null || record.directory === filter.directory) &&
		(filter.conversation === null ||
			(record.kind === "line" ? record.conversation : record.room) === filter.conversation) &&
		(filter.digest === null ||
			(record.kind === "line" &&
				record.attachments.some((attachment) => attachment.blob === filter.digest)));
}

function nullableString(raw: unknown, what: string, maxBytes: number): string | null {
	return raw === null ? null : boundedString(raw, what, maxBytes);
}

function archiveDigest(raw: unknown, what: string): string | null {
	if (raw === null) return null;
	if (typeof raw !== "string" || !/^[0-9a-f]{64}$/.test(raw)) throw new Error(`${what} has an invalid blob digest`);
	return raw;
}

function parseArchiveFilter(raw: unknown): ArchiveFilter {
	if (!Array.isArray(raw) || raw.length !== 7) throw new Error("archive read needs one filter row");
	const kind = raw[2];
	if (kind !== null && kind !== "standing" && kind !== "line") throw new Error("archive filter kind is unknown");
	const conversationKind = raw[3];
	if (conversationKind !== null && conversationKind !== "room" && conversationKind !== "direct") {
		throw new Error("archive filter conversation kind is unknown");
	}
	return {
		source: raw[0] === null ? null : opaqueId(raw[0], "archive source filter"),
		generation: raw[1] === null ? null : opaqueId(raw[1], "archive generation filter"),
		kind,
		conversationKind,
		directory: nullableString(raw[4], "archive directory filter", MAX_ARCHIVE_CONTEXT_BYTES),
		conversation: nullableString(
			raw[5],
			"archive conversation filter",
			MAX_ARCHIVE_CONVERSATION_BYTES,
		),
		digest: archiveDigest(raw[6], "archive digest filter"),
	};
}

function archiveFilterRow(filter: ArchiveFilter): Argument[] {
	return [
		filter.source,
		filter.generation,
		filter.kind,
		filter.conversationKind,
		filter.directory,
		filter.conversation,
		filter.digest,
	];
}

/** A revision or cursor off the wire, as the page's number. */
function safeRevision(raw: unknown, what: string): number {
	if (typeof raw !== "bigint" || raw < 0n || raw > BigInt(Number.MAX_SAFE_INTEGER)) {
		throw new Error(`${what} must be a non-negative safe integer`);
	}
	return Number(raw);
}

export async function issueArchiveShare(
	session: Session,
	archive: Ref,
	id: string,
	label: string,
	filter: ArchiveFilter,
): Promise<string> {
	const raw = await ask(
		session,
		archive,
		"share",
		[id, label, archiveFilterRow(parseArchiveFilter(archiveFilterRow(filter)))],
		"the archive did not answer share",
	);
	if (typeof raw !== "string") {
		throw new Error("the archive answered an invalid durable share sturdyref");
	}
	parseRoomsSturdyref(raw);
	return raw;
}

export function revokeArchiveShare(session: Session, archive: Ref, id: string): Promise<boolean> {
	return ask(session, archive, "revokeShare", [id], "the archive did not answer revokeShare").then((raw) => {
		if (typeof raw !== "boolean") throw new Error("the archive answered revokeShare without a boolean");
		return raw;
	});
}

export async function listArchiveShares(
	session: Session,
	archive: Ref,
): Promise<ArchiveDurableShareView[]> {
	const raw = await ask(session, archive, "shares", [], "the archive did not answer shares");
	if (!Array.isArray(raw)) throw new Error("the archive answered an invalid share list");
	return raw.map((entry) => {
		if (
			!Array.isArray(entry) || entry.length !== 4 || typeof entry[0] !== "string" ||
			typeof entry[1] !== "string" || typeof entry[3] !== "string"
		) {
			throw new Error("the archive answered an invalid durable share");
		}
		parseRoomsSturdyref(entry[3]);
		return {
			id: entry[0],
			label: entry[1],
			filter: parseArchiveFilter(entry[2]),
			sturdyref: entry[3],
		};
	});
}

export async function putArchive(session: Session, archive: Ref, record: ArchiveRecord): Promise<number> {
	const row = archiveRecordRow(record);
	parseArchiveRecord(row);
	return safeRevision(
		await ask(session, archive, "put", [row], "the archive did not answer put"),
		"archive put revision",
	);
}

export async function putArchiveWithAttachments(
	session: Session,
	archive: Ref,
	record: ArchiveLine,
	sources: readonly AttachmentSource[],
): Promise<number> {
	const submitted = {
		...record,
		attachments: record.attachments.map((attachment) => ({ ...attachment, blob: null })),
	};
	const raw = await sendWithAttachments(
		session,
		archive,
		"putFiles",
		[archiveRecordRow(submitted)],
		[...sources],
	);
	return safeRevision(raw, "archive putFiles revision");
}

export async function readArchiveAttachment(
	session: Session,
	archive: Ref,
	record: ArchiveLine,
	index: number,
): Promise<Attachment | null> {
	const metadata = record.attachments[index];
	if (metadata?.blob == null) return null;
	const raw = await askRef(
		session,
		archive,
		"attachment",
		[archiveRecordRow(record), BigInt(index)],
		"the archive did not answer attachment",
		"the archive answered attachment without a capability",
	);
	return { ...metadata, blob: raw };
}

export async function readArchiveBlob(
	session: Session,
	archive: Ref,
	digest: string,
): Promise<Ref> {
	if (!/^[0-9a-f]{64}$/.test(digest)) throw new Error("archive blob needs one content digest");
	return await askRef(
		session,
		archive,
		"blob",
		[digest],
		"the archive did not answer blob",
		"the archive answered blob without a capability",
	);
}

export async function readArchive(
	session: Session,
	archive: Ref,
	filter: ArchiveFilter = ALL_ARCHIVE_RECORDS,
	after = 0,
	limit = MAX_ARCHIVE_READ,
): Promise<ArchivePage> {
	if (!Number.isSafeInteger(after) || after < 0) {
		throw new Error("archive read revision must be a non-negative safe integer");
	}
	if (!Number.isSafeInteger(limit) || limit < 1) throw new Error("archive read limit must be positive");
	const checkedFilter = parseArchiveFilter(archiveFilterRow(filter));
	const effectiveLimit = Math.min(limit, MAX_ARCHIVE_READ);
	const raw = await ask(
		session,
		archive,
		"read",
		[archiveFilterRow(checkedFilter), BigInt(after), BigInt(effectiveLimit)],
		"the archive did not answer read",
	);
	if (!Array.isArray(raw) || raw.length !== 3 || typeof raw[1] !== "boolean" || !Array.isArray(raw[2])) {
		throw new Error("the archive answered an invalid read page");
	}
	const next = safeRevision(raw[0], "archive read cursor");
	if (next < after) throw new Error("the archive answered a regressing read cursor");
	let priorRevision = after;
	const records = raw[2].map((entry): RevisedArchiveRecord => {
		if (!Array.isArray(entry) || entry.length < 2) throw new Error("the archive answered an invalid record");
		const revision = safeRevision(entry[0], "archive record revision");
		if (revision <= priorRevision || revision > next) {
			throw new Error("the archive answered records outside its revision page");
		}
		priorRevision = revision;
		const record = parseArchiveRecord(entry.slice(1));
		if (!archiveMatches(record, checkedFilter)) throw new Error("the archive answered a record outside the filter");
		return { revision, record };
	});
	if (records.length > effectiveLimit) throw new Error("the archive answered too many records");
	if (raw[1] && (records.length !== effectiveLimit || next !== records.at(-1)?.revision)) {
		throw new Error("the archive answered an invalid continuing page");
	}
	return { next, more: raw[1], records };
}

export async function narrowArchive(
	session: Session,
	archive: Ref,
	scope: ArchiveFilter,
	access: "read" | "read-write" = "read",
): Promise<Ref> {
	const checked = parseArchiveFilter(archiveFilterRow(scope));
	return await askRef(
		session,
		archive,
		"narrow",
		[archiveFilterRow(checked), access],
		"the archive did not answer narrow",
		"the archive answered narrow without a capability",
	);
}
