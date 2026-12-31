// A line posted with links alone is said when it gets words: it notifies as an arrival and is never marked edited.
/// <reference lib="dom" />

import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import type { Attachment } from "../../../../lib/attachment.ts";
import type { PresentedLine } from "../../../../web/ui/session/lines/incoming_lines.ts";
import { AttachedSessionFiles, type FileSources } from "../../../../web/ui/session/lines/attached_files.ts";
import { IncomingLines } from "../../../../web/ui/session/lines/incoming_lines.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { RoomsTab } from "../../../../web/ui/session/tab.ts";
import { assertEquals } from "../../../support/assert.ts";

function line(overrides: Partial<PresentedLine<Attachment>>): PresentedLine<Attachment> {
	return {
		conversationId: "dm-id",
		from: "bo",
		text: "",
		at: 1,
		replayed: false,
		lineId: 7,
		change: "said",
		editable: false,
		history: null,
		system: false,
		previewUrls: [],
		links: [["transcript", "https://example.test/transcript"]],
		attachments: [],
		...overrides,
	};
}

function withDirectLine(
	run: (apply: (event: PresentedLine<Attachment>) => void, shown: () => unknown, release: () => void) => void,
) {
	const tab = new RoomsTab();
	tab.store.set({ ...state.initialState(), activeKey: null, convs: new Map(), dirs: new Map() });
	const files = new AttachedSessionFiles({} as unknown as FileSources<Attachment>, tab.store);
	const directory = dirId("directory");
	state.openDir(tab.store, directory, "127.0.0.1:1");
	state.patchDir(tab.store, directory, { nick: "ada", session: "connected" });
	const dm = state.restoreDm(tab.store, directory, "bo", "registration", "dm-id", false, "ada");
	if (dm == null) throw new Error("no direct conversation");
	const projection = new IncomingLines(
		(id) => state.convByPersistId(tab.store, id)?.key ?? null,
		files,
		tab,
	);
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
		run(
			(event) => projection.apply(event),
			() => {
				const item = state.historyOf(tab.store, dm.key).find((c) => c.kind === "chat" && c.lineId === 7);
				return {
					notified: [...notified],
					item: item?.kind === "chat" ? [item.text, item.edited ?? false] : null,
				};
			},
			() => state.patchDir(tab.store, directory, { nick: "", requestedNick: "" }),
		);
	} finally {
		Object.defineProperty(globalThis, "Notification", { configurable: true, value: previous });
		tab.store.set({ notifyOn: false, visible: true });
		files.close();
	}
}

Deno.test("a direct line with links alone is shown and notifies nobody", () => {
	withDirectLine((apply, shown) => {
		apply(line({}));
		assertEquals(shown(), { notified: [], item: ["", false] });
	});
});

Deno.test("the said event that gives a wordless line its words notifies once and is not edited", () => {
	withDirectLine((apply, shown) => {
		apply(line({}));
		apply(line({ text: "the answer", at: 2 }));
		assertEquals(shown(), { notified: ["the answer"], item: ["the answer", false] });
		apply(line({ text: "the answer, revised", change: "edited", at: 3 }));
		assertEquals(shown(), { notified: ["the answer"], item: ["the answer, revised", true] });
	});
});

Deno.test("a reader's own direct line is still theirs after they give their name back", () => {
	withDirectLine((apply, shown, release) => {
		release();
		apply(line({ from: "ada", text: "still me" }));
		assertEquals(shown(), { notified: [], item: ["still me", false] });
		apply(line({ text: "hello", lineId: 8, at: 2 }));
		assertEquals((shown() as { notified: string[] }).notified, ["hello"], "the other person's still notifies");
	});
});

Deno.test("a said event for a line that already had words does not notify again", () => {
	withDirectLine((apply, shown) => {
		apply(line({ text: "hello" }));
		apply(line({ text: "hello again", at: 2 }));
		assertEquals((shown() as { notified: string[] }).notified, ["hello"]);
	});
});
