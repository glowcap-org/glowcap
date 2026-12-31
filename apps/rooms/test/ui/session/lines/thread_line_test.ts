// A thread's own lines reach the store with their place and act, and the main
// log leaves them out. The thread's opener stays, as the anchor of the thread.
/// <reference lib="dom" />

import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import type { Attachment } from "../../../../lib/attachment.ts";
import { placed, readAct, readPlace } from "../../../../lib/room/thread_line.ts";
import type { PresentedLine } from "../../../../web/ui/session/lines/incoming_lines.ts";
import { AttachedSessionFiles, type FileSources } from "../../../../web/ui/session/lines/attached_files.ts";
import { IncomingLines } from "../../../../web/ui/session/lines/incoming_lines.ts";
import { blocksOf } from "../../../../web/ui/content/log_blocks.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { RoomsTab } from "../../../../web/ui/session/tab.ts";
import { assertEquals } from "../../../support/assert.ts";

const WORD = "0123456789abcdef0123456789abcdef";

function line(lineId: number, text: string, parts: unknown): PresentedLine<Attachment> {
	const stated = parts as { place?: string; act?: unknown };
	return {
		conversationId: "dm-id",
		from: "bo",
		text,
		at: lineId,
		replayed: false,
		lineId,
		change: "said",
		editable: false,
		history: null,
		system: false,
		previewUrls: [],
		links: [],
		...placed(stated.place, stated.act),
		attachments: [],
	};
}

Deno.test("a thread line is in the store and absent from the main log", () => {
	const tab = new RoomsTab();
	tab.store.set({ ...state.initialState(), activeKey: null, convs: new Map(), dirs: new Map() });
	const files = new AttachedSessionFiles({} as unknown as FileSources<Attachment>, tab.store);
	try {
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "127.0.0.1:1");
		state.patchDir(tab.store, directory, { nick: "ada", session: "connected" });
		const dm = state.restoreDm(tab.store, directory, "bo", "registration", "dm-id", false);
		if (dm == null) throw new Error("no direct conversation");
		const projection = new IncomingLines(
			(id) => state.convByPersistId(tab.store, id)?.key ?? null,
			files,
			tab,
		);
		projection.apply(line(1, "main", {}));
		projection.apply(line(2, "opens a thread", { place: `opens:${WORD}` }));
		projection.apply(line(3, "in the thread", { place: `in:${WORD}` }));
		projection.apply(line(4, "stopped the turn", { place: `in:${WORD}`, act: ["ocapn://x/s/y", "stop", "00"] }));
		const history = state.historyOf(tab.store, dm.key);
		const chats = history.flatMap((item) => item.kind === "chat" ? [item] : []);
		assertEquals(chats.map((item) => item.place?.kind), [undefined, "opens", "in", "in"]);
		assertEquals(chats[3].act, { on: "ocapn://x/s/y", verb: "stop", body: "00" });
		const drawn = blocksOf(history, null, new Set()).flatMap((block) =>
			block.kind === "group" ? block.group.items.map((item) => item.text) : []
		);
		assertEquals(drawn, ["main", "opens a thread"]);
	} finally {
		files.close();
	}
});

function withDm(run: (apply: (event: PresentedLine<Attachment>) => void, key: string, tab: RoomsTab) => void) {
	const tab = new RoomsTab();
	tab.store.set({ ...state.initialState(), activeKey: null, convs: new Map(), dirs: new Map() });
	const files = new AttachedSessionFiles({} as unknown as FileSources<Attachment>, tab.store);
	const previous = globalThis.Notification;
	const notified: string[] = [];
	Object.defineProperty(globalThis, "Notification", {
		configurable: true,
		value: class {
			static permission = "granted";
			constructor(_title: string, options: { body: string }) {
				notified.push(options.body);
			}
		},
	});
	tab.store.set({ notifyOn: true, visible: false });
	try {
		const directory = dirId("directory");
		state.openDir(tab.store, directory, "127.0.0.1:1");
		state.patchDir(tab.store, directory, { nick: "ada", session: "connected" });
		const dm = state.restoreDm(tab.store, directory, "bo", "registration", "dm-id", false);
		if (dm == null) throw new Error("no direct conversation");
		const projection = new IncomingLines(
			(id) => state.convByPersistId(tab.store, id)?.key ?? null,
			files,
			tab,
		);
		run((event) => projection.apply(event), dm.key, tab);
		lastNotified = notified;
	} finally {
		Object.defineProperty(globalThis, "Notification", { configurable: true, value: previous });
		tab.store.set({ notifyOn: false, visible: true });
		files.close();
	}
}
let lastNotified: string[] = [];

Deno.test("a thread line leaves the unread count, the rule, and the notifications alone", () => {
	withDm((apply, key, tab) => {
		apply(line(1, "in the thread", { place: `in:${WORD}` }));
		apply(line(2, "also in it", { place: `in:${WORD}`, act: ["ocapn://x/s/y", "stop", ""] }));
		assertEquals(state.unreadOf(tab.store, key), { kind: "caught-up" });
		apply(line(3, "a main line", {}));
		const unread = state.unreadOf(tab.store, key);
		assertEquals(unread.kind === "unread" ? unread.count : -1, 1);
		const history = state.historyOf(tab.store, key);
		const main = history.find((item) => item.kind === "chat" && item.lineId === 3);
		assertEquals(unread.kind === "unread" ? unread.from : null, main?.id);
		const shown = blocksOf(history, main?.id ?? null, new Set()).map((block) => block.kind);
		assertEquals(shown.filter((kind) => kind === "unread").length, 1);
		assertEquals(shown.indexOf("unread") < shown.indexOf("group"), true);
	});
	assertEquals(lastNotified, ["a main line"]);
});

Deno.test("the unread rule on a thread line lands on the next line the log draws", () => {
	withDm((apply, key, tab) => {
		apply(line(1, "in the thread", { place: `in:${WORD}` }));
		apply(line(2, "a main line", {}));
		const history = state.historyOf(tab.store, key);
		const thread = history.find((item) => item.kind === "chat" && item.lineId === 1);
		const blocks = blocksOf(history, thread?.id ?? null, new Set());
		assertEquals(blocks.map((block) => block.kind).filter((kind) => kind !== "day"), ["unread", "group"]);
	});
});

Deno.test("a place the room stated but this build cannot read keeps the line out of the main chat", () => {
	withDm((apply, key, tab) => {
		apply(line(1, "bad place", { place: "in:not-a-word" }));
		apply(line(2, "bad act", { act: ["ocapn://x/s/y", "dance", ""] }));
		apply(line(3, "main", {}));
		const history = state.historyOf(tab.store, key);
		const chats = history.flatMap((item) => item.kind === "chat" ? [item] : []);
		assertEquals(chats.map((item) => item.place?.kind), ["unreadable", "unreadable", undefined]);
		const drawn = blocksOf(history, null, new Set()).flatMap((block) =>
			block.kind === "group" ? block.group.items.map((item) => item.text) : []
		);
		assertEquals(drawn, ["main"]);
		const unread = state.unreadOf(tab.store, key);
		assertEquals(unread.kind === "unread" ? unread.count : -1, 1);
	});
});

Deno.test("a place or act the room did not state well reads as unreadable, and none reads as the main stream", () => {
	assertEquals(readPlace(`in:${WORD.toUpperCase()}`), { kind: "unreadable" });
	assertEquals(readPlace("main"), { kind: "unreadable" });
	assertEquals(readPlace(7), { kind: "unreadable" });
	assertEquals(readPlace(""), undefined);
	assertEquals(readPlace(null), undefined);
	assertEquals(readPlace(`opens:${WORD}`), { kind: "opens", word: WORD });
	assertEquals(readAct(["ocapn://x/s/y", "dance", ""]), undefined);
	assertEquals(readAct(["ocapn://x/s/y", "set", "zz"]), undefined);
	assertEquals(readAct(["ocapn://x/s/y", "answer", "0a"]), { on: "ocapn://x/s/y", verb: "answer", body: "0a" });
	assertEquals(placed("", ["bad"]), { place: { kind: "unreadable" } });
	assertEquals(placed(null, null), {});
});
