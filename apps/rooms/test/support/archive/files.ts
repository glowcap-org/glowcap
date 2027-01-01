// Files a test hosts itself: post them on a message, and read one back through
// its capability.

import type { Argument, Behavior, Ref, Session } from "@glowcap/runtime";
import { ask, type RequestSession } from "../../../lib/peer/ask.ts";
import type { Attachment, AttachmentSource } from "../../../lib/attachment.ts";
import { BLOB_CHUNK, MAX_ATTACHMENT_BYTES, TRANSFER_STALL_MS } from "../../../lib/generated/application_data.ts";
import { READ } from "../../../lib/protocol.ts";

/** Answer bounded reads of one file. */
function hostedFile(source: AttachmentSource, size: number): Behavior {
	return async (verb, args): Promise<Uint8Array> => {
		const [offset, maxLen] = args;
		if (verb !== READ || typeof offset !== "bigint" || typeof maxLen !== "bigint") {
			throw new Error("a hosted file answers only a bounded read");
		}
		const start = Math.min(Number(offset), size);
		const length = Math.min(Number(maxLen), BLOB_CHUNK, size - start);
		if (length === 0) return new Uint8Array();
		const chunk = source.bytes?.subarray(start, start + length) ?? await source.read?.(start, length);
		if (chunk == null) throw new Error(`"${source.name}" has no bytes to read`);
		return chunk;
	};
}

/** Send `leading`, then one file record for each source. The local handles go
 * back once the send settles. Answers whatever the target answered. */
export async function sendWithAttachments(
	session: Session,
	target: Ref,
	verb: string,
	leading: Argument[],
	sources: AttachmentSource[],
): Promise<Argument> {
	const refs: Ref[] = [];
	const records: Argument[] = [];
	try {
		for (const source of sources) {
			const size = source.bytes?.length ?? source.size ?? 0;
			const blob = session.spawn(hostedFile(source, size));
			refs.push(blob);
			records.push(
				"file",
				source.name,
				source.mime,
				BigInt(size),
				blob,
				BigInt(source.width ?? 0),
				BigInt(source.height ?? 0),
			);
		}
		return await ask(session, target, verb, [...leading, ...records], "they did not answer the message");
	} finally {
		for (const ref of refs) session.release(ref);
	}
}

/** Pull a whole attachment through its blob capability, one bounded chunk per
 * round trip. The record's size bounds the allocation up front. A blob that
 * answers more than it declared, or dries up short of it, is refused and not
 * trusted. */
export async function fetchBlob(
	session: RequestSession,
	attachment: Attachment,
): Promise<Uint8Array> {
	const { size } = attachment;
	if (!Number.isSafeInteger(size) || size < 0) throw new Error("invalid attachment size");
	if (size > MAX_ATTACHMENT_BYTES) throw new Error(`attachment declares ${size} bytes, over the cap`);
	const out = new Uint8Array(size);
	let got = 0;
	while (got < size) {
		const chunk = await fetchBlobChunk(session, attachment, got, BLOB_CHUNK);
		out.set(chunk, got);
		got += chunk.length;
	}
	return out;
}

/** Read one validated bounded slice. */
async function fetchBlobChunk(
	session: RequestSession,
	attachment: Attachment,
	offset: number,
	maxLen: number,
): Promise<Uint8Array> {
	if (!Number.isSafeInteger(offset) || offset < 0) throw new Error("blob offset must be a non-negative integer");
	if (!Number.isSafeInteger(maxLen) || maxLen <= 0) throw new Error("blob length must be a positive integer");
	if (offset >= attachment.size) return new Uint8Array();
	const expected = Math.min(maxLen, BLOB_CHUNK, attachment.size - offset);
	const chunk = await ask(
		session,
		attachment.blob,
		READ,
		[BigInt(offset), BigInt(expected)],
		`"${attachment.name}" stopped arriving at ${offset} of ${attachment.size} bytes`,
		TRANSFER_STALL_MS,
	);
	if (!(chunk instanceof Uint8Array) || chunk.length === 0 || chunk.length > expected) {
		throw new Error(
			`blob answered ${chunk instanceof Uint8Array ? chunk.length : 0} bytes for a ${expected}-byte read`,
		);
	}
	return chunk;
}
