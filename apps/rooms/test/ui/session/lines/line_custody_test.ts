// Attached line storage owns bounded history, attribution boundaries, and release of file capabilities.
/// <reference lib="dom" />

import "../../../support/match_media.ts";
import type { Attachment } from "../../../../lib/attachment.ts";
import { MAX_SCROLLBACK } from "../../../../lib/limits.ts";
import type { FileSources } from "../../../../web/ui/session/lines/attached_files.ts";

const { AttachedSessionFiles } = await import("../../../../web/ui/session/lines/attached_files.ts");
const state = await import("../../../../web/ui/state/all.ts");
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { assertEquals } = await import("../../../support/assert.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");

function resetRoom(tab: InstanceType<typeof RoomsTab>, name: string) {
	const directory = dirId("directory");
	state.openDir(tab.store, directory, "127.0.0.1:1");
	return state.ensureRoom(tab.store, directory, name, { persistId: name });
}

function attachment(name: string): Attachment {
	return { name, mime: "text/plain", size: 1, width: 0, height: 0, blob: {} as Attachment["blob"] };
}

Deno.test("attached lines release file capability custody whenever they leave the store", () => {
	const tab = new RoomsTab();
	const released: string[] = [];
	const controller = {
		releaseAttachment: (file: Attachment) => released.push(file.name),
	} as unknown as FileSources<Attachment>;
	const files = new AttachedSessionFiles(controller, tab.store);
	const room = resetRoom(tab, "custody");
	const first = attachment("cleared.txt");
	state.deliver(
		tab.store,
		room.key,
		state.chatItem(tab.store, "bo", "first", false, undefined, [files.hold(first)]),
	);
	state.clearHistory(tab.store, room.key);
	assertEquals(released, [first.name]);

	const second = attachment("forgotten.txt");
	state.deliver(
		tab.store,
		room.key,
		state.chatItem(tab.store, "bo", "second", false, undefined, [files.hold(second)]),
	);
	state.forgetConv(tab.store, room.key);
	assertEquals(released, [first.name, second.name]);
	files.close();
});

Deno.test("chronological reconciliation orders its own rows before their boundary", () => {
	const tab = new RoomsTab();
	const room = resetRoom(tab, "ordered-history");
	state.reconcileHistory(
		tab.store,
		room.key,
		[{ from: "cy", text: "later", mine: false, at: 20 }, { from: "bo", text: "earlier", mine: false, at: 10 }],
		"Earlier",
	);
	assertEquals(
		state.historyOf(tab.store, room.key).map((item) => item.text),
		["earlier", "later", "Earlier"],
	);
});

Deno.test("history keeper reconciliation updates the existing semantic boundary without new rows", () => {
	const tab = new RoomsTab();
	const room = resetRoom(tab, "keeper-reconciliation");
	state.reconcileHistory(
		tab.store,
		room.key,
		[{ from: "cy", text: "kept", mine: false, at: 10 }],
		"Messages above are saved on this device",
	);
	state.reconcileHistory(
		tab.store,
		room.key,
		[],
		"Messages above are from the session's archive and saved on this device",
	);
	assertEquals(state.historyOf(tab.store, room.key).map((item) => item.text), [
		"kept",
		"Messages above are from the session's archive and saved on this device",
	]);
});

Deno.test("chronological reconciliation uses conversation order rather than opaque archive identity", () => {
	const tab = new RoomsTab();
	const room = resetRoom(tab, "equal-time-history");
	state.deliver(tab.store, room.key, {
		...state.chatItem(tab.store, "bo", "middle", false, undefined, undefined, 10),
		history: { source: "archive", generation: "generation", id: "10" },
		order: 2,
	});
	state.reconcileHistory(tab.store, room.key, [
		{
			from: "bo",
			text: "last",
			mine: false,
			at: 10,
			history: { source: "archive", generation: "generation", id: "2" },
			order: 3,
		},
		{
			from: "bo",
			text: "first",
			mine: false,
			at: 10,
			history: { source: "archive", generation: "generation", id: "20" },
			order: 1,
		},
	], "Earlier");
	assertEquals(state.historyOf(tab.store, room.key).map((item) => item.text), [
		"first",
		"middle",
		"last",
		"Earlier",
	]);
});

Deno.test("history reconciliation keeps the unread rule on a retained row", () => {
	const tab = new RoomsTab();
	const room = resetRoom(tab, "reconciled-unread");
	for (let at = 0; at < MAX_SCROLLBACK; at += 1) {
		state.deliver(
			tab.store,
			room.key,
			state.chatItem(tab.store, "bo", String(at), false, undefined, undefined, at),
		);
	}
	state.reconcileHistory(tab.store, room.key, [
		{
			from: "cy",
			text: "missed one",
			mine: false,
			at: MAX_SCROLLBACK + 1,
			history: { source: "archive", generation: "generation", id: "missed-one" },
		},
		{
			from: "cy",
			text: "missed two",
			mine: false,
			at: MAX_SCROLLBACK + 2,
			history: { source: "archive", generation: "generation", id: "missed-two" },
		},
	], "Earlier");
	const history = state.historyOf(tab.store, room.key);
	const unread = state.unreadOf(tab.store, room.key);
	assertEquals(unread.kind === "unread" && history.some((item) => item.id === unread.from), true);
	state.clearHistory(tab.store, room.key);
	assertEquals(state.unreadOf(tab.store, room.key).kind, "caught-up");
});
