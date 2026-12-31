// A line row writes its place, act, and number after its links, only when the
// line has some, and the document the runtime writes carries the same three.
// The fixture is the runtime's: its proof reads each document through the serde
// reader and writes it back unchanged.

import { archiveRecordDocument, parseArchiveRecordDocument } from "../../lib/archive/record_document.ts";
import { parseArchiveRecord } from "../../lib/archive/record.ts";
import { archiveRecordRow } from "../support/archive/row.ts";
import { assertEquals } from "../support/assert.ts";

const fixture = JSON.parse(
	await Deno.readTextFile(new URL("../../rust/proofs/fixtures/archive-record-documents.json", import.meta.url)),
) as { documents: Record<string, unknown>[] };
const filed = fixture.documents.filter((document) =>
	document.place !== undefined || document.act !== undefined || document.number !== undefined
);

/** The same document whatever order its keys were written in. */
function canonical(value: unknown): unknown {
	if (Array.isArray(value)) return value.map(canonical);
	if (value === null || typeof value !== "object") return value;
	return Object.fromEntries(
		Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([key, entry]) => [key, canonical(entry)]),
	);
}

function refusal(run: () => unknown): string {
	try {
		run();
		return "";
	} catch (error) {
		return error instanceof Error ? error.message : String(error);
	}
}

Deno.test("a filed line reads, writes, and rows back as it was", () => {
	assertEquals(filed.length >= 3, true);
	for (const document of filed) {
		const record = parseArchiveRecordDocument(document);
		assertEquals(canonical(archiveRecordDocument(record)), canonical(document));
		assertEquals(parseArchiveRecord(archiveRecordRow(record)), record);
	}
});

Deno.test("a line that files nowhere writes no filing slot", () => {
	const plain = fixture.documents.find((document) => document.kind === "line" && document.links === undefined);
	if (plain === undefined) throw new Error("the fixture carries no plain line");
	const row = archiveRecordRow(parseArchiveRecordDocument({ ...plain, state: "present" }));
	assertEquals(row.length, 15);
	const number = parseArchiveRecordDocument({ ...plain, conversationKind: "direct", number: 3 });
	const withNumber = archiveRecordRow(number);
	assertEquals([withNumber.length, withNumber[15], withNumber[16]], [17, null, '{"number":3}']);
});

Deno.test("a filing a line cannot have is refused", () => {
	const room = filed.find((document) => document.conversationKind === "room" && document.act !== undefined);
	const direct = filed.find((document) => document.conversationKind === "direct" && document.number !== undefined);
	if (room === undefined || direct === undefined) throw new Error("the fixture lacks a filed line");
	const parse = (document: unknown) => refusal(() => parseArchiveRecordDocument(document));
	assertEquals(parse({ ...room, number: 4 }), "an archive line files where its conversation cannot");
	assertEquals(parse({ ...room, place: "direct-session" }), "an archive line files where its conversation cannot");
	assertEquals(
		parse({ ...direct, place: "in:0123456789abcdef0123456789abcdef" }),
		"an archive line files where its conversation cannot",
	);
	assertEquals(
		parse({ ...room, state: "withdrawn", text: "", previewUrls: [] }),
		"an archive line files where its conversation cannot",
	);
	assertEquals(parse({ ...room, place: "main" }), "an archive line filing does not read");
	assertEquals(parse({ ...direct, number: 0 }), "an archive line filing does not read");
	assertEquals(parse({ ...direct, act: ["x", "kill", ""] }), "an archive line filing does not read");
	const row = archiveRecordRow(parseArchiveRecordDocument(direct));
	assertEquals(
		refusal(() => parseArchiveRecord(row.slice(0, 15).concat([null]))),
		"an archive line row writes null links only before a filing",
	);
	assertEquals(
		refusal(() => parseArchiveRecord([...row.slice(0, 16), "{}"])),
		"an archive line filing does not read",
	);
	assertEquals(
		refusal(() => parseArchiveRecord([...row.slice(0, 16), '{"extra":1}'])),
		"an archive line filing does not read",
	);
});
