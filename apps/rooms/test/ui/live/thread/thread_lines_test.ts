// An agent's session in its dialog is its conversation seen at the bot's
// thread: the conversation's own log draws the thread's lines and the lines
// that asked its turns wherever they were said, while the main chat leaves the
// thread's lines out. The session's composer is the conversation's, and each
// composer's band follows the region its conversation scrolls in.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement as h, type DragEvent } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../../lib/generated/application_data.ts";
import { THREAD_OPEN_WATCHES, THREAD_STARTING } from "../../../../lib/generated/thread_sample.ts";
import { liveThreadConversationUnavailable, liveThreadTurns } from "../../../../lib/text/live_opened.ts";
import type { Item } from "../../../../web/ui/state/chat/conversation.ts";
import { Composer } from "../../../../web/ui/chat/composer/Composer.tsx";
import { rememberRefusal } from "../../../../web/ui/state/action_refusals.ts";
import { useRoomsState } from "../../../../web/ui/state/use_state.ts";
import { type AppActs, AppActsProvider } from "../../../../web/ui/state/app_acts.ts";
import { useFileDrop } from "../../../../web/ui/chat/composer/files.ts";
import { useColumnTakesFiles } from "../../../../web/ui/chat/writing.tsx";
import { draftKey } from "../../../../web/ui/state/chat/convs.ts";
import { patchDir } from "../../../../web/ui/state/rooms/dirs.ts";
import { setRoomMembership } from "../../../../web/ui/state/rooms/rooms.ts";
import { setDraft } from "../../../../web/ui/state/chat/drafts.ts";
import { RoomsError } from "../../../../lib/error_codes.ts";
import { Conversation } from "../../../../web/ui/chat/Conversation.tsx";
import { LiveOpenedView } from "../../../../web/ui/live/LiveOpenedView.tsx";
import { blocksOf } from "../../../../web/ui/content/log_blocks.ts";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import { useLinePlace } from "../../../../web/ui/live/place.ts";
import { following } from "../../../../web/ui/live/sample.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import {
	at,
	direct,
	HISTORY,
	kindOf,
	line,
	onPage,
	PUBLIC,
	room,
	settles,
	threadLines,
	wholeSample,
} from "../../../support/thread_page.ts";

const limited = new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session");

Deno.test("a session opens retained turns missing from the reader's conversation history", () => {
	const state = THREAD_OPEN_WATCHES;
	const turn = frameOf(kindOf(TRANSCRIPT_KIND), following(wholeSample), settles);
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state }, calls: true },
		settles,
		{
			draws: () => true,
			drawStanding: (_, draw) => draw(turn),
			open: () => {},
		},
	);
	const view = h(LiveOpenedView, { frame, onRetry: () => {} });
	const html = onPage(view, null);
	assert(html.includes(liveThreadConversationUnavailable), html);
	assert(html.includes(liveThreadTurns), html);
	assert(html.includes('class="live-entry-head" aria-haspopup="dialog"'), html);
	assert(!html.includes('class="live-compose"'), html);
	const retained = (history: readonly Item[], place = at("ann")) =>
		(onPage(view, place, history).match(/class="live-entry-head" aria-haspopup="dialog"/g) ?? []).length;
	assertEquals(retained([]), 2, "a reader who joined after both turns can open each one");
	assertEquals(retained(HISTORY), 1, "a turn whose line is already in the log appears only there");
	assertEquals(
		retained([line(43, "builder", "", { lineId: undefined, withdrawn: true })]),
		1,
		"a retired row still counts",
	);
	const dm = { ...at("ann"), room: null, conv: direct.key };
	const numbered = (from: string, number: number) => line(43, from, "", { lineId: undefined, number });
	assertEquals(retained([numbered("builder", 43)], dm), 1, "direct numbers belong to their author");
	assertEquals(
		retained([numbered("ann", 43), numbered("builder", 44)], dm),
		2,
		"another line cannot hide the retained turn",
	);
});

Deno.test("a linked turn that cannot be read still opens and says what happened", () => {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: true },
		settles,
		{
			draws: () => true,
			drawStanding: (_, draw) => draw({ form: "note", note: "Host refused the turn", retry: true }),
			open: () => {},
		},
	);
	const html = onPage(h(LiveOpenedView, { frame, onRetry: () => {} }), null);
	assert(html.includes('class="live-entry-head" aria-haspopup="dialog"'), html);
	assert(html.includes('data-status="failed"'), html);
	assert(html.includes("Host refused the turn"), html);
});

Deno.test("a thread line draws in the session's view under its sender's avatar and name, and not in the main chat", () => {
	const html = threadLines();
	assert(html.includes('class="thread-log"') && !html.includes('id="log"'), "the conversation's log, in the dialog");
	assert(
		/<span class="avatar-chip"[^>]*>B<\/span><div class="stack"><div class="who">bo<\/div>/.test(html),
		"bo's thread line stands beside their avatar under their name",
	);
	assert(html.includes("try the other branch"), html);
	assert(html.includes("look at the build") && html.includes("and the tests"), "the lines that asked its turn");
	assert(html.includes("On it"), "and the agent line that answered");
	assert(!html.includes("lunch, anyone?"), "a main line that asked nothing stays out");
	const main = JSON.stringify(blocksOf(HISTORY, null, new Set()));
	assert(!main.includes("try the other branch"), "the main chat leaves the thread's lines to the thread");
	assert(main.includes("lunch, anyone?") && main.includes("On it"), "and keeps its own and the opener");
	for (const verb of ["stopped", "answered", "set"]) assert(!main.includes(` ${verb} `), `no ${verb} act in main`);
});

Deno.test("the reader's own lines in the thread draw on the right with no name", () => {
	const html = threadLines();
	assert(
		html.includes('<div class="row mine"') && /class="row mine"[^]*?and keep it short/.test(html),
		"ann's thread line is theirs",
	);
	assert(!html.includes('<div class="who">ann</div>'), "no name over the reader's own line");
});

Deno.test("the session's composer is the conversation's, in the dialog, for every member, with its files and the session's standing", () => {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	const html = onPage(frame.reading.opened.compose, at("bo"));
	assert(html.includes('<div class="live-compose">') && html.includes('class="composer"'), html);
	assert(html.includes('id="line-session"') && !html.includes('id="line"'), "its own ids, apart from the column's");
	assert(html.includes('id="filePick-session"'), "it takes files as the conversation's composer does");
	assert(
		Deno.readTextFileSync(new URL("../../../../web/ui/live/thread/ThreadView.tsx", import.meta.url))
			.includes("beside={<ThreadStatus {...drawn} />}"),
		"how the session stands sits by its send, where the composer portals what stands beside it",
	);
	assert(onPage(frame.reading.opened.status, at("bo")) === "", "so the foot draws no second one");
	const before = onPage(frame.reading.opened.compose, at("bo"), HISTORY.slice(0, 2));
	assert(
		before.includes('<div class="live-compose">'),
		"the thread's state names the word, so no opening line is read",
	);
	const starting = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_STARTING }, calls: false },
		settles,
	);
	if (starting.form !== "reading") throw new Error("the thread reads");
	assertEquals(
		onPage(starting.reading.opened.compose, at("bo")),
		"",
		"a room whose thread names no word has nowhere to post",
	);
});

/** Where the `<div` opening at `at` closes in rendered markup. */
function divEnd(html: string, at: number): number {
	let depth = 0;
	for (const tag of html.slice(at).matchAll(/<div[\s>]|<\/div>/g)) {
		depth += tag[0] === "</div>" ? -1 : 1;
		if (depth === 0) return at + tag.index + tag[0].length;
	}
	return -1;
}

const composer = h(Composer, { conv: room });

Deno.test("Send runs a command through a wait that holds messages", () => {
	const held = (text: string, waits: boolean) => {
		const page = onPage(composer, at("bo"), HISTORY, {}, true, (store) => {
			setDraft(store, text, room.key);
			if (waits) rememberRefusal(store, `send:${room.key}`, limited);
		});
		const send = page.match(/<button[^>]*id="sendBtn"[^>]*>/)?.[0];
		assert(send != null, "the composer has its send");
		return send.includes("disabled");
	};
	assertEquals([held("hello", false), held("hello", true), held("/topic hello", true)], [false, true, false]);
});

Deno.test("a short drop leaves the reader named in the sessions they opened", () => {
	const Reader = () => useLinePlace("builder", room.key, PUBLIC).reader;
	const read = (dropped: boolean) =>
		onPage(h(Reader), null, HISTORY, {}, true, (store) => {
			if (dropped) patchDir(store, room.dir, { session: "reconnecting", nick: "" });
		});
	assertEquals([read(false), read(true)], ["ann", "ann"]);
});

Deno.test("a drop stops the send and leaves the words to go on with", () => {
	const drawn = (text: string, dropped: boolean, canPost = true) => {
		const page = onPage(composer, at("bo"), HISTORY, {}, canPost, (store) => {
			setDraft(store, text, room.key);
			if (!dropped) return;
			patchDir(store, room.dir, { session: "disconnected", overdue: true });
			setRoomMembership(store, room.key, { state: "joining" });
		});
		const tag = (name: RegExp) => page.match(name)?.[0].includes("disabled");
		return { field: tag(/<textarea[^>]*>/), send: tag(/<button[^>]*id="sendBtn"[^>]*>/) };
	};
	assertEquals(drawn("half a sent", false), { field: false, send: false });
	assertEquals(drawn("half a sent", true), { field: false, send: true });
	assertEquals(drawn("", true), { field: true, send: undefined }, "an empty field folds away");
	assertEquals(
		drawn("their draft", false, false),
		{ field: true, send: true },
		"a link that only reads keeps no draft",
	);
});

Deno.test("a dropped file goes once, to the nearest field that stands under it", () => {
	const dropped = (text: string, closed: boolean, thread?: string, under = true) => {
		const added: (string | undefined)[] = [];
		let answered = false;
		const event = {
			dataTransfer: fakeHandle<DataTransfer>({ types: ["Files"], files: fakeHandle<FileList>([]) }),
			currentTarget: fakeHandle<HTMLElement>({ contains: () => under }),
			defaultPrevented: false,
			preventDefault() {
				this.defaultPrevented = true;
			},
		};
		const Drop = () => {
			const conv = useRoomsState((state) => state.convs.get(room.key) ?? null);
			const field = useFileDrop(!closed || text !== "", thread);
			const column = useFileDrop(useColumnTakesFiles(conv));
			for (const { over } of [field, column]) over(fakeHandle<DragEvent>(event));
			answered = event.defaultPrevented;
			event.defaultPrevented = false;
			for (const { drop } of [field, column]) drop(fakeHandle<DragEvent>(event));
			return null;
		};
		const app = fakeHandle<AppActs>({ addFiles: (_, into) => added.push(into ?? "main") });
		onPage(h(AppActsProvider, { value: app }, h(Drop)), null, HISTORY, {}, true, (store) => {
			setDraft(store, text, draftKey(room.key, thread));
			if (!closed) return;
			patchDir(store, room.dir, { session: "disconnected", overdue: true });
			setRoomMembership(store, room.key, { state: "joining" });
		});
		return { added, answered };
	};
	for (const thread of [undefined, "word"]) {
		const taken = { added: [thread ?? "main"], answered: true };
		assertEquals(dropped("", false, thread), taken);
		assertEquals(dropped("half a sent", true, thread), taken, "words keep the field standing");
		assertEquals(dropped("", true, thread), { added: [], answered: false });
		assertEquals(dropped("", false, thread, false), { added: [], answered: false }, "a dialog covers the field");
	}
});

Deno.test("each composer's band follows the region its conversation scrolls in, outside it", () => {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	const compose = onPage(frame.reading.opened.compose, at("bo"));
	const view = onPage(h(LiveOpenedView, { frame, onRetry: () => {} }), at("bo"));
	const lines = view.indexOf('<div class="live-scroll end-scroll"');
	assert(lines >= 0, "the session's lines scroll in a region");
	assert(
		view.startsWith('<div class="scroll-foot">', divEnd(view, lines)),
		"the session's band is the next sibling of the region its lines scroll in, not inside it",
	);
	assert(view.includes(`${compose}</div></div>`), "and its composer ends the band and the record");
	const page = onPage(
		h(Conversation, { conv: room }),
		at("bo"),
	);
	const region = page.indexOf('<div class="log-scroll end-scroll"');
	assert(region >= 0 && page.indexOf('id="log"', region) < divEnd(page, region), "the log scrolls in its region");
	const band = divEnd(page, region);
	assert(
		page.startsWith('<div class="scroll-foot">', band),
		"the main band is the next sibling of the region its log scrolls in, not inside it",
	);
	const jump = page.indexOf('id="jump"', band);
	assert(jump > band && jump < page.indexOf('class="composer"', band), "the way back hangs from the band");
	assert(
		page.includes(`${onPage(composer, at("bo"))}</div></div>`),
		"the main composer ends the band and the column",
	);
});

Deno.test("no composer writes a height the page shares", () => {
	const ui = new URL("../../../../web/ui/", import.meta.url);
	const scan = (folder: URL) => {
		for (const entry of Deno.readDirSync(folder)) {
			if (entry.isDirectory) scan(new URL(`${entry.name}/`, folder));
			if (!entry.isFile || !/\.(css|tsx?)$/.test(entry.name)) continue;
			const text = Deno.readTextFileSync(new URL(entry.name, folder));
			assert(!text.includes("--composer-h"), `${entry.name} holds no page-wide composer height`);
		}
	};
	scan(ui);
	for (const entry of Deno.readDirSync(new URL("chat/composer/", ui))) {
		const text = Deno.readTextFileSync(new URL(`chat/composer/${entry.name}`, ui));
		assert(!text.includes("documentElement"), `chat/composer/${entry.name} writes nothing on the page's root`);
	}
});
