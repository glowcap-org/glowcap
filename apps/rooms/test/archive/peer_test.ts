// Process-level proof for the deployable archive peer. The same TCP locator,
// Host seed, publication entropy, and state directory must reproduce one
// sturdyref, and a v1/Syrup client must redeem it after the process restarts.

import { parseSturdyRef } from "@glowcap/runtime";
import type { ArchiveLine } from "../../lib/archive/record.ts";
import {
	ALL_ARCHIVE_RECORDS,
	issueArchiveShare,
	listArchiveShares,
	narrowArchive,
	putArchive,
	putArchiveWithAttachments,
	readArchive,
	readArchiveAttachment,
	readArchiveBlob,
	revokeArchiveShare,
} from "../support/archive/client.ts";
import { fetchBlob } from "../support/archive/files.ts";
import { roomsHost } from "../../lib/peer/locator.ts";
import { roomsAddress } from "../support/sturdyref.ts";
import { stopOwned } from "../support/children.ts";
import { assert } from "../support/assert.ts";
import { nonEphemeralPort } from "../../../../bindings/ts/test/ports.ts";
import { dial, roomsTest } from "../support/rooms_server.ts";
import { readAnnounced } from "../support/announce.ts";

import { startArchivePeer } from "../support/archive_peer.ts";

function refused(work: () => Promise<unknown>): Promise<boolean> {
	return work().then(() => false, () => true);
}

function startPeer(directory: string, port: number): Deno.ChildProcess {
	return startArchivePeer(directory, ["--transport=tcp", `--port=${port}`]);
}

function record(): ArchiveLine {
	return {
		kind: "line",
		source: "restart-source",
		generation: "restart-generation",
		id: "restart-line",
		conversationKind: "direct",
		directory: "ocapn://directory.example",
		conversation: "alice",
		from: "alice",
		text: "survives the peer",
		mine: false,
		at: 1,
		order: 1,
		state: "present",
		previewUrls: [],
		links: [],
		attachments: [],
	};
}

roomsTest("archive sturdyref and records survive the standalone peer restarting", async () => {
	const directory = await Deno.makeTempDir();
	const port = nonEphemeralPort();
	let peer = startPeer(directory, port);
	try {
		const firstLink = await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "archive peer" });
		const parsed = parseSturdyRef(firstLink, "v1_0");
		let session = await dial(roomsAddress(parsed.locator), roomsHost(undefined, "interop"));
		try {
			const archive = await session.enliven(firstLink);
			assert(await putArchive(session, archive, record()) === 1, "peer did not commit its first record");
			const bytes = new TextEncoder().encode("survives as bytes");
			const fileRecord: ArchiveLine = {
				...record(),
				id: "restart-file",
				attachments: [{
					name: "restart.txt",
					mime: "text/plain",
					size: bytes.length,
					width: 0,
					height: 0,
					blob: null,
				}],
			};
			assert(
				await putArchiveWithAttachments(session, archive, fileRecord, [{
					name: "restart.txt",
					mime: "text/plain",
					bytes,
				}]) === 2,
				"peer did not commit its blob record",
			);
		} finally {
			await session.close();
		}

		await stopOwned(peer);
		peer = startPeer(directory, port);
		const secondLink = await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "archive peer" });
		assert(secondLink === firstLink, "restart changed the archive sturdyref");
		session = await dial(roomsAddress(parsed.locator), roomsHost(undefined, "interop"));
		try {
			const archive = await session.enliven(secondLink);
			const page = await readArchive(session, archive, ALL_ARCHIVE_RECORDS);
			assert(page.next === 2, "restart changed the archive cursor");
			assert(page.records[0]?.record.id === "restart-line", "restart lost the archived record");
			const fileRecord = page.records.find((entry) => entry.record.id === "restart-file")?.record;
			assert(fileRecord?.kind === "line", "restart lost the archived file record");
			const attachment = await readArchiveAttachment(session, archive, fileRecord, 0);
			assert(attachment !== null, "restart lost the archived blob capability");
			assert(
				new TextDecoder().decode(await fetchBlob(session, attachment)) === "survives as bytes",
				"restart changed the archived blob bytes",
			);
			session.release(attachment.blob);
			assert(session.profile.captpVersion === "v1_0", "archive peer did not serve the interop floor");
			assert(session.profile.codec === "syrup", "archive peer did not serve Syrup");
		} finally {
			await session.close();
		}
	} finally {
		await stopOwned(peer);
		await Deno.remove(directory, { recursive: true });
	}
});

roomsTest("an archive-peer share redeems after restart and stays revoked", async () => {
	const directory = await Deno.makeTempDir();
	const port = nonEphemeralPort();
	const shareId = "00000000-0000-4000-8000-00000000000a";
	let peer = startPeer(directory, port);
	let session: Awaited<ReturnType<typeof dial>> | null = null;
	try {
		const root = await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "archive peer" });
		const parsed = parseSturdyRef(root, "v1_0");
		session = await dial(roomsAddress(parsed.locator), roomsHost(undefined, "interop"));
		const archive = await session.enliven(root);
		assert(await putArchive(session, archive, record()) === 1, "peer did not commit the shared record");
		const filter = {
			...ALL_ARCHIVE_RECORDS,
			kind: "line" as const,
			conversationKind: "direct" as const,
			directory: record().directory,
			conversation: record().conversation,
		};
		const shareLink = await issueArchiveShare(session, archive, shareId, "Direct alice", filter);
		assert(
			(await listArchiveShares(session, archive))[0]?.sturdyref === shareLink,
			"the issued share was absent from the whole archive",
		);
		const shared = await session.enliven(shareLink);
		const page = await readArchive(session, shared, ALL_ARCHIVE_RECORDS);
		assert(page.records[0]?.record.id === "restart-line", "the durable share did not answer its scoped records");
		await session.close();
		session = null;

		await stopOwned(peer);
		peer = startPeer(directory, port);
		await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "restored archive peer" });
		session = await dial(roomsAddress(parsed.locator), roomsHost(undefined, "interop"));
		const restoredShare = await session.enliven(shareLink);
		assert(
			(await readArchive(session, restoredShare)).records[0]?.record.id === "restart-line",
			"restart lost the durable archive share",
		);
		const restoredRoot = await session.enliven(root);
		assert(await revokeArchiveShare(session, restoredRoot, shareId) === true, "revokeShare did not tombstone");
		const liveShare = session;
		assert(
			await refused(() => readArchive(liveShare, restoredShare)),
			"a live durable share still answered after revocation",
		);
		await session.close();
		session = null;

		await stopOwned(peer);
		peer = startPeer(directory, port);
		await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "twice-restored archive peer" });
		session = await dial(roomsAddress(parsed.locator), roomsHost(undefined, "interop"));
		assert(
			await refused(() => session!.enliven(shareLink)),
			"restart republished a revoked archive share",
		);
	} finally {
		await session?.close().catch(() => {});
		await stopOwned(peer);
		await Deno.remove(directory, { recursive: true });
	}
});

roomsTest("an archive peer holds a narrowed reference to its scope", async () => {
	const directory = await Deno.makeTempDir();
	const peer = startPeer(directory, nonEphemeralPort());
	let session: Awaited<ReturnType<typeof dial>> | null = null;
	try {
		const root = await readAnnounced(peer, { token: "ROOMS-ARCHIVE-LISTENING", who: "archive peer" });
		const live = session = await dial(
			roomsAddress(parseSturdyRef(root, "v1_0").locator),
			roomsHost(undefined, "interop"),
		);
		const archive = await live.enliven(root);
		const keep = (line: ArchiveLine, text: string) => {
			const bytes = new TextEncoder().encode(text);
			const file = { name: "kept.txt", mime: "text/plain" };
			const attachments = [{ ...file, size: bytes.length, width: 0, height: 0, blob: null }];
			return putArchiveWithAttachments(live, archive, { ...line, attachments }, [{ ...file, bytes }]);
		};
		const elsewhere: ArchiveLine = { ...record(), id: "elsewhere", directory: "ocapn://elsewhere.example" };
		await keep(record(), "kept here");
		await keep(elsewhere, "kept elsewhere");
		const stored = async (id: string) => {
			const found = (await readArchive(live, archive)).records.find((entry) => entry.record.id === id)?.record;
			assert(found?.kind === "line", `the archive lost ${id}`);
			return found;
		};
		const here = await stored("restart-line");
		const foreign = await stored("elsewhere");
		const digestOf = (line: ArchiveLine) => {
			const digest = line.attachments[0]?.blob;
			assert(digest != null, `${line.id} lost its file bytes`);
			return digest;
		};
		const scope = { ...ALL_ARCHIVE_RECORDS, directory: record().directory };

		const reader = await narrowArchive(live, archive, scope);
		const seen = (await readArchive(live, reader)).records.map((entry) => entry.record.id);
		assert(seen.join() === "restart-line", "a narrowed reader saw another directory");
		const blob = await readArchiveBlob(live, reader, digestOf(here));
		assert(
			new TextDecoder().decode(await fetchBlob(live, { ...here.attachments[0], blob })) === "kept here",
			"a narrowed reader could not read its own file",
		);
		assert(
			await refused(() => readArchiveBlob(live, reader, digestOf(foreign))),
			"a digest reached a file outside the narrowed scope",
		);
		assert(
			await refused(() => readArchiveAttachment(live, reader, foreign, 0)),
			"a line reached a file outside the narrowed scope",
		);
		assert(await refused(() => putArchive(live, reader, record())), "a narrowed reader wrote");
		assert(
			await refused(() => narrowArchive(live, reader, ALL_ARCHIVE_RECORDS, "read-write")),
			"a narrowed reader widened to writing",
		);

		const writer = await narrowArchive(live, archive, scope, "read-write");
		await putArchive(live, writer, { ...record(), id: "written" });
		assert(await refused(() => putArchive(live, writer, elsewhere)), "a narrowed writer left its directory");

		// The reference names the bytes it was given for, so new bytes under the
		// same line must not arrive through it.
		await keep({ ...record(), state: "edited" }, "different");
		assert(
			await refused(() => fetchBlob(live, { ...here.attachments[0], blob })),
			"a file reference moved to replacement bytes",
		);
	} finally {
		await session?.close().catch(() => {});
		await stopOwned(peer);
		await Deno.remove(directory, { recursive: true });
	}
});
