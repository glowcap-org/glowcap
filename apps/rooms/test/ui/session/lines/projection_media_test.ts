// Attached media projection starts only the bounded automatic fetches its policy permits.
/// <reference lib="dom" />

import "../../../support/match_media.ts";
const { IncomingLines } = await import("../../../../web/ui/session/lines/incoming_lines.ts");
const state = await import("../../../../web/ui/state/all.ts");
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { assertEquals } = await import("../../../support/assert.ts");

Deno.test("attached image lines and refiles start their bounded automatic fetch", () => {
	const tab = new RoomsTab();
	const opened: { key: string; id: number }[] = [];
	const files = {
		hold(attachment: { name: string; mime: string; size: number; width: number; height: number }) {
			return state.attachmentView(tab.store, {
				name: attachment.name,
				mime: attachment.mime,
				size: attachment.size,
				width: attachment.width,
				height: attachment.height,
			});
		},
		open(key: string, id: number) {
			opened.push({ key, id });
		},
		release() {},
		markLost() {},
	};
	const directory = dirId("image-directory");
	state.openDir(tab.store, directory, "127.0.0.1:8");
	const openedRoom = state.ensureRoom(tab.store, directory, "images", { persistId: "image-room" });
	state.patchDir(tab.store, directory, { nick: "ada", session: "connected" });
	state.switchTo(tab.store, openedRoom.key);
	const projection = new IncomingLines(
		(id) => state.convByPersistId(tab.store, id)?.key ?? null,
		files as unknown as import("../../../../web/ui/session/lines/attached_files.ts").AttachedSessionFiles,
		tab,
	);
	const image = (name: string) => ({
		name,
		mime: "image/png",
		size: 80,
		blob: {} as import("@glowcap/runtime").Ref,
		width: 4,
		height: 2,
	});
	const event = (sequence: number, change: "said" | "refiled", name: string, lineId: number) => ({
		source: "images",
		sequence,
		conversationId: "image-room",
		from: "bo",
		text: name,
		at: sequence,
		replayed: false,
		lineId,
		change,
		editable: false,
		system: false,
		history: null,
		previewUrls: [],
		links: [],
		attachments: [image(name)],
	});
	projection.apply(event(1, "said", "first.png", 1));
	projection.apply(event(2, "refiled", "replacement.png", 1));
	assertEquals(opened.length, 2);
	tab.store.set({ ignored: new Set(["bo"]) });
	projection.apply(event(3, "said", "silenced.png", 2));
	assertEquals(opened.length, 2);
	const room = [...tab.store.get().convs.values()].find((conversation) =>
		conversation.type !== "directory" && conversation.persistId === "image-room"
	);
	if (room != null) state.forgetConv(tab.store, room.key);
	state.forgetDir(tab.store, directory);
	tab.store.set({ ignored: new Set() });
});

Deno.test("a picture still drawing names its button by the wait, with no status inside it", async () => {
	const { createElement } = await import("react");
	const { renderToStaticMarkup } = await import("react-dom/server");
	const { AttachedMedia } = await import("../../../../web/ui/message/LineFiles.tsx");
	const { fileLoading } = await import("../../../../lib/text/page.ts");
	const file = { id: 1, name: "cat.png", mime: "image/png", size: 10, url: "blob:cat", preview: "pending" as const };
	const viewer = { id: "view", open() {} };
	const draw = (drawn: typeof file | Omit<typeof file, "preview">) =>
		renderToStaticMarkup(
			createElement(AttachedMedia, {
				file: drawn,
				convKey: "c",
				sending: false,
				layout: "natural",
				viewer,
			}),
		);
	const drawing = draw(file);
	assertEquals(drawing.includes(`aria-label="${fileLoading("cat.png")}"`), true, drawing);
	assertEquals(drawing.includes('role="status"'), false, "a status inside a button has nothing to tell");
	const { preview: _, ...drawn } = file;
	assertEquals(draw(drawn).includes('aria-label="View cat.png"'), true, "a drawn picture is named by what it opens");
});
