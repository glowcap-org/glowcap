// A replay of the archive files each line where it was said. A thread's lines
// come back with their place, act, and number, and the main chat leaves the
// thread's lines out as it did when they were live.
/// <reference lib="dom" />

import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import type { ArchiveLine } from "../../../../lib/archive/record.ts";
import { blocksOf } from "../../../../web/ui/content/log_blocks.ts";
import { reconcileAttachedHistory } from "../../../../web/ui/session/lines/history_reconciliation.ts";
import { RoomsTab } from "../../../../web/ui/session/tab.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { assertEquals } from "../../../support/assert.ts";

const WORD = "0123456789abcdef0123456789abcdef";
const TARGET = "oca" + "pn://x/s/y";

function record(id: number, text: string, filing: Partial<ArchiveLine>): ArchiveLine {
	return {
		kind: "line",
		source: "source",
		generation: "generation",
		id: String(id),
		conversationKind: "direct",
		directory: "directory",
		conversation: "alice",
		from: "alice",
		text,
		mine: false,
		at: id,
		order: id,
		state: "present",
		previewUrls: [],
		links: [],
		attachments: [],
		...filing,
	};
}

Deno.test("a replay files a thread's lines at their place and the main chat leaves them out", () => {
	const tab = new RoomsTab();
	const conv = state.restoreDm(tab.store, dirId("directory"), "alice", "reg", "direct", false);
	if (conv == null) throw new Error("the conversation was not restored");
	try {
		reconcileAttachedHistory(tab, conv.key, [
			record(1, "main", { number: 7 }),
			record(2, "opens a thread", { place: { kind: "opens", word: WORD } }),
			record(3, "stop it", {
				place: { kind: "in", word: WORD },
				act: { on: TARGET, verb: "stop", body: "" },
			}),
		], null);
		const history = state.historyOf(tab.store, conv.key);
		const chats = history.flatMap((item) => item.kind === "chat" ? [item] : []);
		assertEquals(chats.map((item) => item.text), ["main", "opens a thread", "stop it"]);
		assertEquals(chats.map((item) => item.place?.kind), [undefined, "opens", "in"]);
		assertEquals(chats[0].number, 7);
		assertEquals(chats[2].act, { on: TARGET, verb: "stop", body: "" });
		const drawn = blocksOf(history, null, new Set()).flatMap((block) =>
			block.kind === "group" ? block.group.items.map((item) => item.text) : []
		);
		assertEquals(drawn, ["main", "opens a thread"]);
	} finally {
		state.forgetConv(tab.store, conv.key);
	}
});
