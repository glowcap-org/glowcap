// The archive record as one wire row. The Rust archive reads and writes the
// same rows, and the shared fixture holds both sides to them.

import { type ArchiveLine, parseArchiveRecord } from "../../lib/archive/record.ts";
import { archiveRecordRow } from "../support/archive/row.ts";
import { assertEquals } from "../support/assert.ts";

const linked: ArchiveLine = {
	kind: "line",
	source: "link-recorder",
	generation: "link-generation",
	id: "link-line",
	conversationKind: "direct",
	directory: "link-directory",
	conversation: "alice",
	from: "alice",
	text: "the transcript",
	mine: false,
	at: 1,
	order: 1,
	state: "present",
	previewUrls: [],
	links: [["transcript", "ocapn://abc.tcp-testing-only/s/one"]],
	attachments: [],
};

function refused(row: unknown): string {
	try {
		parseArchiveRecord(row);
		return "";
	} catch (error) {
		return error instanceof Error ? error.message : String(error);
	}
}

Deno.test("a line's links travel as the row's sixteenth value and a row without it has none", () => {
	const row = archiveRecordRow(linked);
	assertEquals(row.length, 16);
	assertEquals(row[15], '[["transcript","ocapn://abc.tcp-testing-only/s/one"]]');
	assertEquals(parseArchiveRecord(row), linked);
	const unlinked = archiveRecordRow({ ...linked, links: [] });
	assertEquals(unlinked.length, 15);
	assertEquals(parseArchiveRecord(unlinked), { ...linked, links: [] });
	assertEquals(parseArchiveRecord(row.slice(0, 14)), { ...linked, links: [], previewUrls: [] });
});

Deno.test("a line row's links are refused unless they are one to four pairs of text", () => {
	const row = archiveRecordRow(linked);
	const refusal = (value: unknown) => refused([...row.slice(0, 15), value]);
	assertEquals(refusal(7), "archive line links must be text");
	assertEquals(refusal("not json"), "archive line links are not a list of kinds and links");
	assertEquals(refusal("[]"), "an archive line carries one to 4 links when it carries any");
	assertEquals(
		refusal(JSON.stringify(Array(5).fill(["a", "b"]))),
		"an archive line carries one to 4 links when it carries any",
	);
	assertEquals(refusal('[["a"]]'), "an archive line link is a kind and a link");
	assertEquals(refusal('[["", "b"]]'), "archive link kind may not be empty");
	assertEquals(
		refusal('[["transcript","https://example.com"]]'),
		"an archive line link needs a kind word and a share link",
	);
	assertEquals(
		refusal('[["Transcript","ocapn://abc.tcp-testing-only/s/one"]]'),
		"an archive line link needs a kind word and a share link",
	);
	assertEquals(refusal(JSON.stringify([linked.links[0], linked.links[0]])), "an archive line cannot repeat a link");
	assertEquals(refused([...row, "extra"]), "an archive line filing does not read");
	assertEquals(refused([...row, "{}", "extra"]), "an archive line row has the wrong shape");
});

Deno.test("a withdrawn line carries no links", () => {
	const row = archiveRecordRow({ ...linked, state: "withdrawn", text: "" });
	assertEquals(refused(row), "a withdrawn archive line must erase its links");
});

// The Rust archive contract proof reads the same rows as this parser.
Deno.test("the two archive bindings accept the same legacy, linked, and filed wire rows", async () => {
	const fixture = JSON.parse(
		await Deno.readTextFile(new URL("../../rust/proofs/fixtures/archive.json", import.meta.url)),
	) as { records: readonly { input: readonly unknown[]; output: readonly unknown[]; valid: boolean }[] };
	const convert = (value: unknown): unknown => {
		if (Array.isArray(value)) return value.map(convert);
		if (value !== null && typeof value === "object" && "integer" in value && typeof value.integer === "string") {
			return BigInt(value.integer);
		}
		return value;
	};
	for (const { input, valid } of fixture.records) {
		assertEquals(refused(convert(input)) === "", valid, JSON.stringify(input));
	}
	for (const [id, fields] of [["line", 14], ["line-links", 16], ["line-number", 17], ["line-thread", 17]] as const) {
		const record = fixture.records.find(({ input, valid }) => valid && input[3] === id && input.length === fields);
		if (record === undefined) throw new Error(`the shared archive fixture lacks ${id}`);
		const output = archiveRecordRow(parseArchiveRecord(convert(record.input)));
		const actual = JSON.parse(
			JSON.stringify(output, (_, value) => typeof value === "bigint" ? { integer: String(value) } : value),
		);
		assertEquals(actual, record.output);
	}
});
