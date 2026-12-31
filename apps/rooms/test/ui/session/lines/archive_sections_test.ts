// The combined archive view's store seam (ADR-0044): re-reading one shared
// account revises what it showed, edits replace, withdrawals empty, new lines
// join their section, and never prepends a second copy. A section that only
// grew keeps its one divider. The reader's own live traffic is untouched.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import { assertEquals } from "../../../support/assert.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import type { ArchiveLine } from "../../../../lib/archive/record.ts";
import type { Attachment } from "../../../../lib/attachment.ts";
import type { FileSources } from "../../../../web/ui/session/lines/attached_files.ts";
import { archivedBytesUnavailable } from "../../../../lib/text/attached.ts";

Object.defineProperty(globalThis, "localStorage", {
	configurable: true,
	value: { getItem: () => null, setItem() {}, removeItem() {} },
});

const state = await import("../../../../web/ui/state/all.ts");
const { reconcileSharedArchive } = await import("../../../../web/ui/session/lines/shared_archive.ts");
const { AttachedSessionFiles } = await import("../../../../web/ui/session/lines/attached_files.ts");
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");

function shared(id: string, order: number, text: string, over: Partial<ArchiveLine> = {}): ArchiveLine {
	return {
		kind: "line",
		source: "alice-source",
		generation: "alice-generation",
		id,
		conversationKind: "direct",
		directory: "directory",
		conversation: "alice",
		from: "alice",
		text,
		mine: true,
		at: order,
		order,
		state: "present",
		previewUrls: [],
		links: [],
		attachments: [],
		...over,
	};
}

function chatRows(tab: InstanceType<typeof RoomsTab>, key: string) {
	return state.historyOf(tab.store, key).map((item) =>
		item.kind === "chat"
			? { kind: item.kind, text: item.text, edited: item.edited === true, withdrawn: item.withdrawn === true }
			: { kind: item.kind, text: item.text }
	);
}

Deno.test("re-reading a shared account revises in place and never doubles a line", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg-1", "direct-1", false);
	if (conv == null) throw new Error("the direct conversation was not restored");

	reconcileSharedArchive(tab, conv.key, [shared("one", 1, "first"), shared("two", 2, "second")], "alice", null);
	const once = chatRows(tab, conv.key);
	assertEquals(once.map((row) => row.kind), ["chat", "chat", "sys"], "two lines under one divider");
	assertEquals(once[1].text, "second");

	// The second read of the same account carries an edit, a withdrawal, and a
	// line the first read predates.
	reconcileSharedArchive(
		tab,
		conv.key,
		[
			shared("one", 1, "first, reconsidered", { state: "edited" }),
			shared("two", 2, "", { state: "withdrawn" }),
			shared("three", 3, "third"),
		],
		"alice",
		null,
	);
	const twice = chatRows(tab, conv.key);
	assertEquals(twice.map((row) => row.kind), ["chat", "chat", "chat", "sys"], "no line or divider doubled");
	assertEquals(twice[0], { kind: "chat", text: "first, reconsidered", edited: true, withdrawn: false });
	assertEquals(twice[1], { kind: "chat", text: "", edited: false, withdrawn: true });
	assertEquals(twice[2].text, "third");

	// A reader's own live line survives beside the account, unattributed to it.
	state.deliver(tab.store, conv.key, state.chatItem(tab.store, "me", "live words", true));
	reconcileSharedArchive(tab, conv.key, [shared("three", 3, "third")], "alice", null);
	const afterLive = chatRows(tab, conv.key);
	assertEquals(
		afterLive.map((row) => row.text),
		[
			"first, reconsidered",
			"",
			"third",
			"Earlier messages alice shared from their archive (alice-so, conversation alice-ge). A record, not live chat.",
			"live words",
		],
		"the account keeps its section; the live line never joins it",
	);
	// And a silent re-read (the account shrank by eviction elsewhere) removes
	// nothing: absence is not a withdrawal.
	assertEquals(afterLive.filter((row) => row.kind === "chat").length, 4);
	state.forgetConv(tab.store, conv.key);
});

Deno.test("shared archive rereads refresh file metadata without borrowing byte authority", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	const first = shared("file", 1, "caption", {
		state: "edited",
		attachments: [{ name: "first.txt", mime: "text/plain", size: 1, width: 0, height: 0, blob: "a".repeat(64) }],
	});
	const drawn = () => {
		const item = state.historyOf(tab.store, conv.key).find((item) => item.kind === "chat");
		if (item?.kind !== "chat") throw new Error("archive line missing");
		return item;
	};
	try {
		reconcileSharedArchive(tab, conv.key, [first], "alice", null);
		const original = drawn();
		assertEquals(original.edited, true, "the first read preserves edit state");
		const replacement = {
			...first,
			from: "bob",
			at: 2,
			order: 2,
			attachments: [{
				name: "second.png",
				mime: "image/png",
				size: 2,
				width: 2,
				height: 1,
				blob: "b".repeat(64),
			}],
		};
		reconcileSharedArchive(tab, conv.key, [replacement], "alice", null);
		const changed = drawn();
		assertEquals(changed.id, original.id);
		assertEquals([changed.from, changed.at, changed.order, changed.mine], ["bob", 2, 2, false]);
		assertEquals(changed.attachments?.[0], {
			id: changed.attachments![0].id,
			name: "second.png",
			mime: "image/png",
			size: 2,
			width: 2,
			height: 1,
			archiveDigest: "b".repeat(64),
			lost: true,
			error: archivedBytesUnavailable,
		});
		reconcileSharedArchive(tab, conv.key, [replacement], "alice", null);
		assertEquals(drawn() === changed, true, "an unchanged shared read does not redraw");
		reconcileSharedArchive(tab, conv.key, [{ ...replacement, attachments: [] }], "alice", null);
		assertEquals(drawn().attachments, undefined, "removed files leave the view");
	} finally {
		state.forgetConv(tab.store, conv.key);
	}
});

Deno.test("a shared account names the bytes of a file already on screen without replacing it", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	const digest = "a".repeat(64);
	const line = shared("file", 1, "caption", {
		attachments: [{ name: "cat.png", mime: "image/png", size: 1, width: 1, height: 1, blob: digest }],
	});
	const file = () => {
		const item = state.historyOf(tab.store, conv.key).find((item) => item.kind === "chat");
		if (item?.kind !== "chat" || item.attachments == null) throw new Error("the file is missing");
		return item.attachments[0];
	};
	try {
		reconcileSharedArchive(tab, conv.key, [line], "alice", null);
		const { id } = file();
		const live = { archiveDigest: undefined, lost: false, error: undefined, url: "blob:cat" };
		state.updateAttachments(tab.store, conv.key, new Map([[id, live]]));
		reconcileSharedArchive(tab, conv.key, [line], "alice", null);
		const { url, lost, archiveDigest } = file();
		assertEquals([file().id, url, lost, archiveDigest], [id, "blob:cat", false, digest]);
	} finally {
		state.forgetConv(tab.store, conv.key);
	}
});

Deno.test("shared sections keep exact identity and chronology as rows and standing change", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	try {
		reconcileSharedArchive(tab, conv.key, [shared("middle", 2, "middle")], "alice", null);
		reconcileSharedArchive(tab, conv.key, [shared("early", 1, "early"), shared("late", 3, "late")], "alice", null);
		assertEquals(chatRows(tab, conv.key).filter((row) => row.kind === "chat").map((row) => row.text), [
			"early",
			"middle",
			"late",
		]);
		const standing = {
			kind: "standing" as const,
			source: "alice-source",
			generation: "alice-generation",
			id: "standing",
			conversationKind: "room" as const,
			directory: "directory",
			conversation: "general",
			room: "general",
			nick: "alice",
			at: 1,
		};
		reconcileSharedArchive(tab, conv.key, [standing], "alice", null);
		reconcileSharedArchive(tab, conv.key, [standing], "alice renamed", null);
		assertEquals(chatRows(tab, conv.key).filter((row) => row.kind === "sys").length, 1);
		// These recorder identities have identical display abbreviations.
		reconcileSharedArchive(
			tab,
			conv.key,
			[shared("other", 4, "other", { source: "alice-source-2" })],
			"alice renamed",
			null,
		);
		assertEquals(chatRows(tab, conv.key).filter((row) => row.kind === "sys").length, 2);
	} finally {
		state.forgetConv(tab.store, conv.key);
	}
});

Deno.test("a shared account fetches its pictures once they stand in the log, and leaves other files to a press", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	const file = (name: string, mime: string) => ({
		name,
		mime,
		size: 1,
		width: 1,
		height: 1,
		blob: "a".repeat(64),
	});
	const opened: (string | undefined)[] = [];
	const files = {
		holdArchived: (record: ArchiveLine, index: number) =>
			state.attachmentView(tab.store, record.attachments[index]),
		adoptArchived() {},
		release() {},
		open(key: string, id: number) {
			const views = state.historyOf(tab.store, key)
				.flatMap((item) => item.kind === "chat" ? item.attachments ?? [] : []);
			opened.push(views.find((view) => view.id === id)?.name);
		},
	};
	const line = shared("files", 1, "", {
		attachments: [file("cat.png", "image/png"), file("notes.txt", "text/plain")],
	});
	reconcileSharedArchive(tab, conv.key, [line], "alice", { files, source: () => null });
	assertEquals(opened, ["cat.png"]);
	state.forgetConv(tab.store, conv.key);
});

Deno.test("a file the archive holds no bytes for keeps the source it arrived with", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	const read: string[] = [];
	const files = new AttachedSessionFiles(
		fakeHandle<FileSources<Attachment>>({
			fetchAttachment: ({ name }) => {
				read.push(name);
				return new Promise<never>(() => {});
			},
			releaseAttachment() {},
		}),
		tab.store,
	);
	const notes = { name: "notes.txt", mime: "text/plain", size: 1, width: 0, height: 0, blob: null };
	const line = shared("files", 1, "", { attachments: [notes] });
	const held = {
		files: {
			holdArchived: () => files.hold(fakeHandle<Attachment>({ name: notes.name, mime: notes.mime, size: 1 })),
			adoptArchived: files.adoptArchived.bind(files),
			release: files.release.bind(files),
			open: files.open.bind(files),
		},
		source: () => {
			throw new Error("the archive was asked for bytes it does not hold");
		},
	};
	try {
		reconcileSharedArchive(tab, conv.key, [line], "alice", held);
		reconcileSharedArchive(tab, conv.key, [line], "alice", held);
		const [view] = state.historyOf(tab.store, conv.key)
			.flatMap((item) => item.kind === "chat" ? item.attachments ?? [] : []);
		files.open(conv.key, view.id);
		assertEquals(read, ["notes.txt"]);
	} finally {
		files.close();
		state.forgetConv(tab.store, conv.key);
	}
});
