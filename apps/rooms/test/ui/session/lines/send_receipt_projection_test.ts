// A committed room receipt correlates the server's normalized echo with the
// original gesture in either arrival order, without guessing from its text.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { assertEquals } from "../../../support/assert.ts";
import type { Attachment } from "../../../../lib/attachment.ts";
const state = await import("../../../../web/ui/state/all.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { IncomingLines } = await import("../../../../web/ui/session/lines/incoming_lines.ts");
const { AttachedSessionFiles } = await import("../../../../web/ui/session/lines/attached_files.ts");

for (const echoFirst of [true, false]) {
	Deno.test(`normalized send receipt preserves one bubble and file owner, echo first: ${echoFirst}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		state.patchDir(tab.store, directory, { nick: "ada" });
		const room = state.ensureRoom(tab.store, directory, "garden", { persistId: "conversation" });
		state.setRoomMembership(tab.store, room.key, { state: "joined" });
		let released = 0;
		const files = new AttachedSessionFiles({
			fetchAttachment: () => Promise.resolve(new Uint8Array()),
			releaseAttachment: () => {
				released++;
			},
		}, tab.store);
		const projection = new IncomingLines(() => room.key, files, tab);
		const attachment: Attachment = {
			name: "before.txt",
			mime: "text/plain",
			size: 1,
			width: 0,
			height: 0,
			blob: {} as Attachment["blob"],
		};
		const placeholder = state.attachmentView(tab.store, attachment);
		const original = state.chatItem(tab.store, "ada", "", true, "sending", [placeholder], 1);
		state.deliver(tab.store, room.key, { ...original, awaitingReceipt: true });
		const coordinates = { source: "archive", generation: "original", id: "7" };
		const echo = () =>
			projection.apply({
				conversationId: "conversation",
				from: "ada",
				text: "before.txt",
				at: 2,
				replayed: false,
				lineId: 7,
				change: "said",
				editable: true,
				history: coordinates,
				system: false,
				previewUrls: [],
				links: [],
				attachments: [attachment],
				number: 7,
			});
		try {
			if (echoFirst) echo();
			state.confirmSentLine(tab.store, room.key, original.id, { id: 7, history: coordinates, held: true });
			if (!echoFirst) echo();
			const lines = state.historyOf(tab.store, room.key).filter((item) => item.kind === "chat");
			assertEquals(lines.length, 1);
			const line = lines[0];
			if (line.kind !== "chat") throw new Error("chat");
			assertEquals(line.at, original.at);
			assertEquals([line.id, line.text, line.lineId, line.number, line.history, line.state], [
				original.id,
				"before.txt",
				7,
				7,
				coordinates,
				undefined,
			]);
			assertEquals(files.retains(line.attachments![0].id), true);
			assertEquals(released, 0, "the committed echo's file custody was released during correlation");
		} finally {
			files.close();
			state.forgetConv(tab.store, room.key);
		}
		assertEquals(released, 1, "the surviving file occurrence must retire exactly once");
	});
}

const { reconcileSharedArchive } = await import("../../../../web/ui/session/lines/shared_archive.ts");

Deno.test("shared archive rereads publish edits and withdrawals as one history revision", () => {
	const tab = new RoomsTab();
	const direct = state.restoreDm(tab.store, dirId("directory"), "bob", "registration", "direct", false);
	if (direct == null) throw new Error("direct conversation missing");
	const records: import("../../../../lib/archive/record.ts").ArchiveLine[] = Array.from(
		{ length: 32 },
		(_, index) => ({
			kind: "line",
			source: "shared-archive",
			generation: "first",
			id: String(index),
			conversationKind: "direct",
			directory: "directory",
			conversation: "bob",
			from: "bob",
			text: "original",
			mine: false,
			at: index,
			order: index,
			state: "present",
			previewUrls: [],
			links: [],
			attachments: [],
		}),
	);
	try {
		reconcileSharedArchive(tab, direct.key, records, "bob", null);
		const before = state.historyOf(tab.store, direct.key).filter((item) => item.kind === "chat");
		let writes = 0;
		const set = tab.store.set.bind(tab.store);
		tab.store.set = (patch) => {
			if (patch.histories != null) writes++;
			set(patch);
		};
		reconcileSharedArchive(
			tab,
			direct.key,
			records.map((record, index) => ({
				...record,
				state: index % 2 === 0 ? "edited" : "withdrawn",
				text: index % 2 === 0 ? "changed" : "",
			})),
			"bob",
			null,
		);
		assertEquals(writes, 1);
		const after = state.historyOf(tab.store, direct.key).filter((item) => item.kind === "chat");
		assertEquals(after.map((item) => item.id), before.map((item) => item.id));
		assertEquals(after.map((item) => item.text), records.map((_, index) => index % 2 === 0 ? "changed" : ""));
		assertEquals(after.map((item) => item.withdrawn), records.map((_, index) => index % 2 !== 0));
	} finally {
		state.forgetConv(tab.store, direct.key);
	}
});

for (const archiveFirst of [true, false]) {
	Deno.test(`direct send receipt unifies archive replay without mutation authority, archive first: ${archiveFirst}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		const direct = state.restoreDm(tab.store, directory, "bob", "bob-registration", "direct", false);
		if (direct == null) throw new Error("direct conversation");
		const original = state.chatItem(tab.store, "ada", "hello", true, "sending", undefined, 1);
		state.deliver(tab.store, direct.key, { ...original, awaitingReceipt: true });
		const history = { source: "direct-archive", generation: "first", id: "7" };
		const replay = () =>
			reconcileSharedArchive(
				tab,
				direct.key,
				[{
					...history,
					kind: "line",
					conversationKind: "direct",
					directory: "directory",
					conversation: "bob",
					from: "ada",
					text: "hello",
					mine: true,
					at: 1,
					order: 7,
					state: "present",
					previewUrls: [],
					links: [],
					attachments: [],
				}],
				"ada",
				null,
			);
		try {
			if (archiveFirst) replay();
			state.confirmSentLine(tab.store, direct.key, original.id, { id: 7, history, held: false });
			if (!archiveFirst) replay();
			const rows = state.historyOf(tab.store, direct.key).filter((item) => item.kind === "chat");
			assertEquals(rows.length, 1);
			assertEquals([rows[0].id, rows[0].at, rows[0].lineId, rows[0].history, rows[0].held, rows[0].state], [
				original.id,
				original.at,
				7,
				history,
				false,
				undefined,
			]);
		} finally {
			state.forgetConv(tab.store, direct.key);
		}
	});
}

for (const archived of [false, true]) {
	Deno.test(`a retired receipt preserves a newer numeric identity, archived: ${archived}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		const room = state.ensureRoom(tab.store, directory, "garden", { persistId: "conversation" });
		state.setRoomMembership(tab.store, room.key, { state: "joined" });
		const original = state.chatItem(tab.store, "ada", "original", true, "sending", undefined, 1);
		state.deliver(tab.store, room.key, { ...original, awaitingReceipt: true, operation: "op" });
		const history = { source: "archive", generation: "original", id: "7" };
		const echo = state.chatItem(tab.store, "ada", archived ? "original" : "newer", true);
		state.deliver(tab.store, room.key, { ...echo, lineId: 7, held: true, ...(archived ? { history } : {}) });
		try {
			state.confirmSentLine(tab.store, room.key, original.id, { history, held: false });
			const lines = state.historyOf(tab.store, room.key).filter((row) => row.kind === "chat");
			assertEquals(
				lines.map((row) => [row.id, row.text, row.lineId, row.held, row.state]),
				archived
					? [[original.id, "original", 7, true, undefined]]
					: [[original.id, "original", undefined, false, undefined], [echo.id, "newer", 7, true, undefined]],
			);
		} finally {
			state.forgetConv(tab.store, room.key);
		}
	});
}

for (const confirmed of [false, true]) {
	Deno.test(`an ended notice prevents receipt naming before refresh, previously confirmed: ${confirmed}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		const room = state.ensureRoom(tab.store, directory, "garden", { persistId: "conversation" });
		state.setRoomMembership(tab.store, room.key, { state: "joined" });
		const original = state.chatItem(tab.store, "ada", "sent", true, "sending");
		state.deliver(tab.store, room.key, original);
		try {
			if (confirmed) state.confirmSentLine(tab.store, room.key, original.id, { id: 7, held: true });
			state.setRoomMembership(tab.store, room.key, { state: "unavailable", issue: "ended" });
			state.confirmSentLine(tab.store, room.key, original.id, { id: 7, held: true });
			const line = state.historyOf(tab.store, room.key).find((row) => row.kind === "chat")!;
			assertEquals([line.lineId, line.held, line.state], [undefined, false, undefined]);
		} finally {
			state.forgetConv(tab.store, room.key);
		}
	});
}

for (const committedFirst of [false, true]) {
	Deno.test(`correlated echoes keep identical posts and another viewer distinct, commitment first: ${committedFirst}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		state.patchDir(tab.store, directory, { nick: "ada" });
		const room = state.ensureRoom(tab.store, directory, "garden", { persistId: "conversation" });
		state.setRoomMembership(tab.store, room.key, { state: "joined" });
		const projection = new IncomingLines(() => room.key, null, tab);
		const originals = ["first", "second"].map((operation) => {
			const line = state.chatItem(tab.store, "ada", "same", true, "sending");
			state.deliver(tab.store, room.key, { ...line, operation, awaitingReceipt: true });
			return line;
		});
		const echo = (operation: string, lineId: number) =>
			projection.apply({
				conversationId: "conversation",
				operation,
				from: "ada",
				text: "same",
				at: 2,
				replayed: false,
				lineId,
				change: "said",
				editable: false,
				history: null,
				system: false,
				previewUrls: [],
				links: [],
				attachments: [],
			});
		if (committedFirst) state.confirmSentOperations(tab.store, new Set(["first", "second"]));
		echo("second", 8);
		assertEquals(
			state.historyOf(tab.store, room.key).map((line) => line.id),
			originals.map((line) => line.id),
		);
		echo("another-viewer", 9);
		echo("first", 7);
		echo("second", 8);
		assertEquals(state.historyOf(tab.store, room.key).length, 3);
		for (const [index, id] of [7, 8].entries()) {
			state.confirmSentLine(tab.store, room.key, originals[index].id, { id, held: true });
		}
		const lines = state.historyOf(tab.store, room.key);
		assertEquals(lines.length, 3);
		assertEquals(lines.slice(0, 2).map((line) => line.id), originals.map((line) => line.id));
		state.forgetConv(tab.store, room.key);
	});
}

for (const released of [false, true]) {
	Deno.test(`the room's copy settles a line shown as not confirmed, receipt released: ${released}`, () => {
		const tab = new RoomsTab();
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "directory");
		state.patchDir(tab.store, directory, { nick: "ada" });
		const room = state.ensureRoom(tab.store, directory, "garden", { persistId: "conversation" });
		state.setRoomMembership(tab.store, room.key, { state: "joined" });
		const projection = new IncomingLines(() => room.key, null, tab);
		const original = state.chatItem(tab.store, "ada", "words", true, "sending");
		state.deliver(tab.store, room.key, { ...original, operation: "first", awaitingReceipt: true });
		try {
			if (released) state.releaseSentLine(tab.store, "first");
			else state.updateItem(tab.store, room.key, original.id, { state: "unconfirmed" });
			projection.apply({
				conversationId: "conversation",
				operation: "first",
				from: "ada",
				text: "words",
				at: 2,
				replayed: false,
				lineId: 7,
				change: "said",
				editable: false,
				history: null,
				system: false,
				previewUrls: [],
				links: [],
				attachments: [],
			});
			const lines = state.historyOf(tab.store, room.key).filter((row) => row.kind === "chat");
			assertEquals(lines.map((line) => [line.id, line.state, line.lineId]), [[original.id, undefined, 7]]);
		} finally {
			state.forgetConv(tab.store, room.key);
		}
	});
}
