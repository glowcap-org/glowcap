// The member-owned archive is ordinary baseline OCapN application protocol,
// not a Rust-codec-only browser shortcut. A floor-only client fetches the
// live object, writes through it, and reads the same source/generation back.

import {
	ALL_ARCHIVE_RECORDS,
	ARCHIVE_READ,
	archiveBehavior,
	type ArchiveLine,
	archiveRecordRow,
	MAX_ARCHIVE_FACETS_PER_SESSION,
	MAX_ARCHIVE_READ,
	MemoryArchiveBackend,
	parseArchiveRecord,
	spawnArchive,
} from "../../lib/archive/protocol.ts";
import {
	narrowArchive,
	putArchive,
	putArchiveWithAttachments,
	readAllArchiveRecords,
	readArchive,
	readArchiveAttachment,
	readArchiveBlob,
} from "../support/archive/client.ts";
import { fetchBlob } from "../../lib/attachment.ts";
import { loopbackTcpDesignator, roomsHost, roomsListen } from "../../lib/locator.ts";
import { assert, assertEquals } from "../assert.ts";
import { dial, roomsTest } from "../support/rooms_server.ts";

roomsTest("the archive contract crosses the Goblins-compatible v1/Syrup floor", async () => {
	const server = await roomsListen("127.0.0.1", 0, roomsHost());
	const serving = (async () => {
		for await (const session of server) {
			session.publish("archive", archiveBehavior(new MemoryArchiveBackend()));
			session.publish("endlessArchive", (verb, args) => {
				if (verb !== ARCHIVE_READ || typeof args[1] !== "bigint") throw new Error("endless archive read only");
				const after = Number(args[1]);
				const records = Array.from({ length: MAX_ARCHIVE_READ }, (_, offset) => {
					const revision = after + offset + 1;
					const record: ArchiveLine = {
						kind: "line",
						source: "filler-source",
						generation: "filler-generation",
						id: `filler-${revision}`,
						conversationKind: "direct",
						directory: "filler-directory",
						conversation: "filler-conversation",
						from: "filler",
						text: "still promising more",
						mine: false,
						at: revision,
						order: revision,
						state: "present",
						previewUrls: [],
						links: [],
						attachments: [],
					};
					return [BigInt(revision), ...archiveRecordRow(record)];
				});
				return [BigInt(after + records.length), true, records];
			});
			session.publish("revisingArchive", (verb, args) => {
				if (verb !== ARCHIVE_READ || typeof args[1] !== "bigint") throw new Error("revising archive read only");
				const after = Number(args[1]);
				const row = (revision: number, id: string, text: string) => {
					const record: ArchiveLine = {
						kind: "line",
						source: "revising-source",
						generation: "revising-generation",
						id,
						conversationKind: "direct",
						directory: "revising-directory",
						conversation: "revising-conversation",
						from: "reviser",
						text,
						mine: false,
						at: revision,
						order: revision,
						state: revision === 1 ? "present" : "edited",
						previewUrls: [],
						links: [],
						attachments: [],
					};
					return [BigInt(revision), ...archiveRecordRow(record)];
				};
				if (after === 0) {
					const records = Array.from(
						{ length: MAX_ARCHIVE_READ },
						(_, offset) => row(offset + 1, offset === 0 ? "revised" : `other-${offset}`, "old"),
					);
					return [BigInt(MAX_ARCHIVE_READ), true, records];
				}
				return [BigInt(MAX_ARCHIVE_READ + 1), false, [
					row(MAX_ARCHIVE_READ + 1, "revised", "new"),
				]];
			});
			void session.serve().catch(() => {});
		}
	})();
	const session = await dial(loopbackTcpDesignator(server.port), roomsHost(undefined, "interop"));
	try {
		assert(session.profile.captpVersion === "v1_0", "archive session did not settle the interop floor");
		assert(session.profile.codec === "syrup", "archive session did not settle Syrup");
		// A browser-owned archive is hosted on the same concrete session its
		// application calls. There is no inbound remote turn in that case, so the
		// spawned root must carry the session on which its returned facet belongs.
		const ownedArchive = spawnArchive(session, new MemoryArchiveBackend());
		const ownedFacet = await narrowArchive(session, ownedArchive, ALL_ARCHIVE_RECORDS);
		session.release(ownedFacet);
		session.release(ownedArchive);
		const archive = await session.fetch("archive");
		const record: ArchiveLine = {
			kind: "line",
			source: "floor-recorder",
			generation: "floor-conversation",
			id: "floor-line",
			conversationKind: "direct",
			directory: loopbackTcpDesignator(server.port),
			conversation: "alice",
			from: "alice",
			text: "kept over the floor",
			mine: false,
			at: 1,
			order: 1,
			state: "present",
			previewUrls: [],
			links: [],
			attachments: [],
		};
		assert(await putArchive(session, archive, record) === 1, "archive put did not allocate its first revision");
		const page = await readArchive(session, archive, {
			...ALL_ARCHIVE_RECORDS,
			source: record.source,
			generation: record.generation,
		});
		assert(page.records.length === 1, "archive read did not return its floor-written line");
		const returned = page.records[0]?.record;
		assert(returned?.source === record.source, "archive read changed the recorder source");
		assert(returned?.generation === record.generation, "archive read changed the conversation generation");

		const bytes = new TextEncoder().encode("kept blob bytes");
		const fileRecord: ArchiveLine = {
			...record,
			id: "floor-file",
			text: "file",
			attachments: [{
				name: "floor.txt",
				mime: "text/plain",
				size: bytes.length,
				width: 0,
				height: 0,
				blob: null,
			}],
		};
		await putArchiveWithAttachments(session, archive, fileRecord, [{
			name: "floor.txt",
			mime: "text/plain",
			bytes,
		}]);
		const filePage = await readArchive(session, archive, {
			...ALL_ARCHIVE_RECORDS,
			source: fileRecord.source,
			generation: fileRecord.generation,
		});
		const storedFile = filePage.records.find((entry) => entry.record.id === fileRecord.id)?.record;
		assert(storedFile?.kind === "line", "archive blob line did not return");
		const archivedFile = await readArchiveAttachment(session, archive, storedFile, 0);
		assert(archivedFile !== null, "archive did not return its retained blob capability");
		assert(
			new TextDecoder().decode(await fetchBlob(session, archivedFile)) === "kept blob bytes",
			"archive blob bytes changed over the floor",
		);
		session.release(archivedFile.blob);
		const originalFile = await readArchiveAttachment(session, archive, storedFile, 0);
		assert(originalFile !== null, "archive did not mint a reader for the original file revision");

		const elsewhere = { ...record, id: "elsewhere", directory: "ocapn://elsewhere.example" };
		await putArchive(session, archive, elsewhere);
		const elsewhereBytes = new TextEncoder().encode("foreign blob bytes");
		const elsewhereFile = {
			...fileRecord,
			id: "elsewhere-file",
			directory: "ocapn://elsewhere.example",
			attachments: [{
				name: "floor.txt",
				mime: "text/plain",
				size: elsewhereBytes.length,
				width: 0,
				height: 0,
				blob: null,
			}],
		};
		await putArchiveWithAttachments(session, archive, elsewhereFile, [{
			name: "floor.txt",
			mime: "text/plain",
			bytes: elsewhereBytes,
		}]);
		const localRead = await narrowArchive(session, archive, {
			...ALL_ARCHIVE_RECORDS,
			directory: record.directory,
		}, "read");
		const localPage = await readArchive(session, localRead);
		assert(localPage.records.length === 2, "a directory facet disclosed another directory");
		assert(
			localPage.records.some((entry) => entry.record.id === record.id) &&
				localPage.records.some((entry) => entry.record.id === fileRecord.id),
			"a directory facet lost one of its permitted lines",
		);
		const all = await readArchive(session, archive);
		const storedElsewhere = all.records.find((entry) => entry.record.id === elsewhereFile.id)?.record;
		assert(storedElsewhere?.kind === "line", "archive lost the foreign scoped file line");
		let blobRefusal = "";
		try {
			await readArchiveAttachment(session, localRead, storedElsewhere, 0);
		} catch (error) {
			blobRefusal = error instanceof Error ? error.message : String(error);
		}
		assert(blobRefusal.includes("does not permit"), "a scoped archive facet disclosed another directory's blob");
		const localDigest = storedFile.kind === "line" ? storedFile.attachments[0]?.blob : null;
		assert(typeof localDigest === "string", "the scoped file line lost its digest");
		const hashed = await readArchiveBlob(session, localRead, localDigest);
		assert(
			new TextDecoder().decode(
				await fetchBlob(session, {
					name: "floor.txt",
					mime: "text/plain",
					size: bytes.length,
					width: 0,
					height: 0,
					blob: hashed,
				}),
			) === "kept blob bytes",
			"blob(digest) did not return the scoped facet's bytes",
		);
		session.release(hashed);
		await putArchiveWithAttachments(session, archive, {
			...fileRecord,
			state: "edited",
			attachments: [{ ...fileRecord.attachments[0], name: "renamed.txt" }],
		}, [{ name: "renamed.txt", mime: "text/plain", bytes }]);
		assert(
			new TextDecoder().decode(await fetchBlob(session, originalFile)) === "kept blob bytes",
			"a metadata-only revision revoked unchanged content bytes",
		);

		// A file capability is content authority, not a live coordinate lookup.
		// Replacing the line's file must make an already-minted reader refuse;
		// serving the replacement bytes under the original digest would retarget
		// a capability the holder already received.
		const replacementBytes = new Uint8Array(bytes.length).fill(0x78);
		await putArchiveWithAttachments(session, archive, { ...fileRecord, state: "edited" }, [{
			name: "floor.txt",
			mime: "text/plain",
			bytes: replacementBytes,
		}]);
		let replacedRead = "";
		try {
			await fetchBlob(session, originalFile);
		} catch (error) {
			replacedRead = error instanceof Error ? error.message : String(error);
		} finally {
			session.release(originalFile.blob);
		}
		assert(
			replacedRead.includes("unavailable through this facet"),
			"an archived-file capability retargeted to replacement bytes",
		);

		const foreignDigest = storedElsewhere.attachments[0]?.blob;
		assert(typeof foreignDigest === "string", "the foreign file line lost its digest");
		blobRefusal = "";
		try {
			await readArchiveBlob(session, localRead, foreignDigest);
		} catch (error) {
			blobRefusal = error instanceof Error ? error.message : String(error);
		}
		assert(
			blobRefusal.includes("unavailable through this facet"),
			"blob(digest) looked up a digest outside the held facet",
		);
		let refused = "";
		try {
			await putArchive(session, localRead, { ...record, id: "read-only-write" });
		} catch (error) {
			refused = error instanceof Error ? error.message : String(error);
		}
		assert(refused.includes("read-only"), "a read-only archive facet accepted a write");

		const localWriter = await narrowArchive(session, archive, {
			...ALL_ARCHIVE_RECORDS,
			directory: record.directory,
		}, "read-write");
		await putArchive(session, localWriter, { ...record, id: "local-write", text: "written through a facet" });
		refused = "";
		try {
			await putArchive(session, localWriter, { ...elsewhere, id: "escaped-write" });
		} catch (error) {
			refused = error instanceof Error ? error.message : String(error);
		}
		assert(refused.includes("does not permit"), "a scoped writer escaped its directory");

		const conversationRead = await narrowArchive(session, localWriter, {
			...ALL_ARCHIVE_RECORDS,
			conversation: record.conversation,
		}, "read");
		refused = "";
		try {
			await narrowArchive(session, conversationRead, ALL_ARCHIVE_RECORDS, "read-write");
		} catch (error) {
			refused = error instanceof Error ? error.message : String(error);
		}
		assert(refused.includes("cannot be widened"), "a nested read facet widened back to write authority");

		const endless = await session.fetch("endlessArchive");
		refused = "";
		try {
			await readAllArchiveRecords(session, endless);
		} catch (error) {
			refused = error instanceof Error ? error.message : String(error);
		}
		assert(refused.includes("record ceiling"), "a peer could make a whole-archive walk allocate without limit");
		const revising = await session.fetch("revisingArchive");
		const revised = await readAllArchiveRecords(session, revising);
		assert(revised.length === MAX_ARCHIVE_READ, "a revision repeated its logical archive record");
		const updated = revised.find((record) => record.id === "revised");
		assert(
			updated?.kind === "line" && updated.text === "new",
			"a later archive revision did not replace the earlier page's record",
		);

		const quotaSession = await dial(loopbackTcpDesignator(server.port), roomsHost(undefined, "interop"));
		try {
			const quotaArchive = await quotaSession.fetch("archive");
			for (let minted = 0; minted < MAX_ARCHIVE_FACETS_PER_SESSION; minted += 1) {
				const facet = await narrowArchive(quotaSession, quotaArchive, ALL_ARCHIVE_RECORDS);
				quotaSession.release(facet);
			}
			refused = "";
			try {
				await narrowArchive(quotaSession, quotaArchive, ALL_ARCHIVE_RECORDS);
			} catch (error) {
				refused = error instanceof Error ? error.message : String(error);
			}
			assert(refused.includes("mint ceiling"), "facet churn escaped its per-session mint ceiling");
		} finally {
			await quotaSession.close().catch(() => {});
		}
	} finally {
		await session.close().catch(() => {});
		(server as unknown as { close?: () => void }).close?.();
		await Promise.allSettled([serving]);
	}
});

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
