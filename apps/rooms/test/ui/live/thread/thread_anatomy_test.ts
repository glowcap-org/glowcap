// What an agent's session says that the main chat does not, and the parts the
// two draw alike. A session's lines mark where each turn was asked: in the
// room's own conversation, in the session alone, in a direct conversation,
// or by the agent's schedule. Its lines say so before anything asked, its
// foot says where to ask again once it ended, and its composer keeps the
// main stream's typing and element ids to the main chat. A turn's card wears
// one look in both views. The thread model is ADR-0079.
/// <reference lib="dom" />
import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import { createElement as h, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { THREAD_KIND } from "../../../../lib/generated/application_data.ts";
import { THREAD_OPEN_OPERATES, THREAD_OPEN_WATCHES } from "../../../../lib/generated/thread_sample.ts";
import type { Transcript, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import type { LinePlace } from "../../../../lib/room/thread_line.ts";
import { liveThreadStatusWords } from "../../../../lib/text/live.ts";
import {
	liveAskedDirect,
	liveAskedDirectSession,
	liveAskedFiles,
	liveAskedHere,
	liveAskedInRoom,
	liveAskedSchedule,
	liveComposeEnded,
	liveSettingOn,
	liveSharedSettings,
	liveThreadAskHere,
	liveThreadNoTurns,
	liveThreadReset,
} from "../../../../lib/text/live_opened.ts";
import { type AppActs, AppActsProvider } from "../../../../web/ui/state/app_acts.ts";
import { type SessionActs, SessionActsProvider } from "../../../../web/ui/session/acts.ts";
import {
	CAUGHT_UP,
	type Conv,
	type DmConv,
	type Item,
	type RoomConv,
} from "../../../../web/ui/state/chat/conversation.ts";
import { RoomsStoreProvider } from "../../../../web/ui/state/use_state.ts";
import { openedHead } from "../../../../web/ui/live/OpenedCard.tsx";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import type { LiveCall } from "../../../../web/ui/live/kind.ts";
import { Asked } from "../../../../web/ui/live/transcript/Asked.tsx";
import { titleOf } from "../../../../web/ui/live/transcript/title.ts";
import { openedKind } from "../../../../web/ui/live/opened_kinds.ts";
import { type LivePlace, LivePlaceProvider } from "../../../../web/ui/live/place.ts";
import { WritingProvider } from "../../../../web/ui/chat/writing.tsx";
import { ModalProvider } from "../../../../web/ui/behavior/modal.ts";
import { Composer } from "../../../../web/ui/chat/composer/Composer.tsx";
import { type ConversationParts, ConversationPartsContext } from "../../../../web/ui/message/conversation_parts.ts";
import { Log } from "../../../../web/ui/chat/Log.tsx";
import { SessionProvider } from "../../../../web/ui/session/context.tsx";
import type { StopWord } from "../../../../web/ui/session/following.ts";
import type { RoomsSession } from "../../../../web/ui/session/session.ts";
import { ensureRoom } from "../../../../web/ui/state/chat/convs.ts";
import { openDir, patchDir } from "../../../../web/ui/state/rooms/dirs.ts";
import { RoomsStore } from "../../../../web/ui/state/store.ts";
import { initializeApplication } from "../../../support/application.ts";
import { pageMarkup } from "../../../support/page_markup.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { registrationId } from "../../../support/registration.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

await initializeApplication();

const home = dirId("127.0.0.1:1");
const room = ((): RoomConv => {
	const store = new RoomsStore();
	try {
		return {
			...ensureRoom(store, home, "general", { persistId: "general" }),
			membership: { state: "joined" },
			membershipKind: "participant",
		};
	} finally {
		store.dispose();
	}
})();
const direct: DmConv = {
	type: "dm",
	id: "builder",
	persistId: "dm-builder",
	key: "dm:builder",
	dir: home,
	peerRegistrationId: registrationId(7),
	nick: "ada",
	line: { state: "live" },
};
const WORD = "0123456789abcdef0123456789abcdef";
const inThread: LinePlace = { kind: "in", word: WORD };

const viewer = fakeHandle<RoomsSession>({
	subscribe: () => () => {},
	drafts: fakeHandle<RoomsSession["drafts"]>({ failure: () => undefined }),
});

const parts: ConversationParts = {
	Log,
	Composer,
};

function line(id: number, from: string, text: string, place?: LinePlace): Item {
	return { kind: "chat", id, from, text, mine: from === "ann", at: id, lineId: id, ...(place ? { place } : {}) };
}

// ann asked in #general (41), bo asked in the session (45), builder answered
// in #general (43), and builder's scheduled check-in landed in the session
// (50). cy's line (44) asked nothing.
const ROOM_HISTORY: readonly Item[] = [
	line(41, "ann", "look at the build"),
	line(43, "builder", "On it", { kind: "opens", word: WORD }),
	line(44, "cy", "lunch, anyone?"),
	line(45, "bo", "try the other branch", inThread),
	line(50, "builder", "Daily check: all green", inThread),
];
const DIRECT_HISTORY: readonly Item[] = [
	line(41, "ann", "look at the build"),
	line(43, "builder", "On it"),
	line(45, "bo", "try the other branch", { kind: "direct-session" }),
	line(50, "builder", "Daily check: all green"),
];

const ref = (id: number, from: string) => ({ id, from, at: id });

/** The sample session with `turns` and `status` in place of its own. */
function thread(turns: readonly unknown[], status = "open"): string {
	return JSON.stringify({ ...JSON.parse(THREAD_OPEN_WATCHES), turns, status });
}
const ASKED = thread([
	{
		transcript: { kind: "transcript", reference: 2 },
		asked: { lines: { lines: [ref(41, "ann"), ref(45, "bo")] } },
		line: ref(43, "builder"),
	},
	{ transcript: { kind: "transcript", reference: 3 }, asked: "schedule", line: ref(50, "builder") },
]);

const settles: LiveCall = () => Promise.resolve("");

/** The session's opened view parts, from the session's copy `state`. */
function threadFrame(state: string, calls: boolean, stopped?: StopWord) {
	const kind = openedKind(THREAD_KIND);
	if (kind == null) throw new Error("the thread kind is registered");
	const copy = { revision: "1", state };
	const frame = frameOf(
		kind,
		stopped == null ? { phase: "following", copy, calls } : { phase: "stopped", stopped, copy },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	return frame;
}

function opened(state: string, stopped?: StopWord) {
	return threadFrame(state, false, stopped).reading.opened;
}

function settingsMarkup(state: string, calls: boolean) {
	return pageMarkup(openedHead(threadFrame(state, calls)).settings);
}

Deno.test("shared sessions disclose memory scope even without editable controls", () => {
	const state = JSON.stringify({ ...JSON.parse(THREAD_OPEN_OPERATES), shared_settings: true });
	const controls = settingsMarkup(state, true);
	const note = controls.match(/<p class="live-meta guidance" id="([^"]+)"/);
	assert(note != null, controls);
	assert(controls.includes(liveSharedSettings), controls);
	assertEquals(controls.split(`aria-describedby="${note[1]}"`).length - 1, 2);
	assert(settingsMarkup(state, false).includes(liveSharedSettings), "read-only viewers need the same warning");
	assert(!settingsMarkup(THREAD_OPEN_OPERATES, true).includes(liveSharedSettings), "old views keep local settings");
});

/** `node` drawn on a page whose conversation `conv` holds `history`, with
 * `typers` at their keyboards there. */
function onPage(
	node: ReactNode,
	conv: Conv,
	history: readonly Item[],
	typers: readonly string[] = [],
	canPost = false,
	ignored: readonly string[] = [],
): string {
	const store = new RoomsStore();
	openDir(store, home, "127.0.0.1:1");
	patchDir(store, home, { nick: "ann", session: "connected" });
	store.set({
		ignored: new Set(ignored),
		convs: new Map([[conv.key, conv]]),
		histories: new Map([[conv.key, history]]),
		typers: new Map([[conv.key, new Set(typers)]]),
	});
	if (canPost) {
		store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	}
	store.api.getInitialState = store.api.getState;
	const place: LivePlace = {
		poster: "builder",
		room: conv.type === "room" ? "#general" : null,
		reader: "ann",
		conv: conv.key,
		line: "turn",
	};
	try {
		return renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: store },
				h(
					AppActsProvider,
					{ value: fakeHandle<AppActs>({}) },
					h(
						SessionActsProvider,
						{ value: fakeHandle<SessionActs>({}) },
						h(
							ConversationPartsContext.Provider,
							{ value: parts },
							h(
								SessionProvider,
								{ value: viewer },
								h(
									ModalProvider,
									null,
									h(LivePlaceProvider, { value: place }, h(WritingProvider, { conv }, node)),
								),
							),
						),
					),
				),
			),
		);
	} finally {
		store.dispose();
	}
}

Deno.test("a posting member can read a retained session's settings without changing them", () => {
	const state = THREAD_OPEN_WATCHES;
	const current = opened(state);
	assert(
		onPage(current.settings, direct, [], [], true).includes('role="switch"'),
		"the member can edit the live view",
	);
	for (const stopped of ["opening", "unreachable"] as const) {
		const saved = opened(state, stopped);
		const html = onPage(saved.settings, direct, [], [], true);
		assert(html.includes("Opus") && html.includes(liveSettingOn("Thinking")), html);
		assert(!html.includes("<button"), html);
	}
});

/** Each origin mark in `html`, as its kind and words, in the order drawn. */
function marks(html: string): string[] {
	return [...html.matchAll(/<span class="live-ask-where" data-asked="([\w-]+)"><svg[^]*?<\/svg>([^<]*)<\/span>/g)]
		.map(([, kind, words]) => `${kind}: ${words}`);
}

/** The row of the line that says `text`, up to the next row. */
function rowOf(html: string, text: string): string {
	const at = html.indexOf(text);
	assert(at >= 0, `the lines hold "${text}"`);
	const start = html.lastIndexOf('<div class="row', at);
	const end = html.indexOf('<div class="row', at);
	return html.slice(start, end < 0 ? undefined : end);
}

Deno.test("a session in a room marks each ask by where it was said, and the check-in its schedule began", () => {
	const html = onPage(opened(ASKED).body, room, ROOM_HISTORY);
	assertEquals(marks(html), [
		`room: ${liveAskedInRoom("#general")}`,
		`here: ${liveAskedHere("#general")}`,
		`schedule: ${liveAskedSchedule}`,
	]);
	assert(marks(rowOf(html, "look at the build")).length === 1, "the room's ask carries its mark");
	assert(marks(rowOf(html, "try the other branch"))[0].startsWith("here"), "the session's ask carries its own");
	assert(marks(rowOf(html, "Daily check")).length === 1, "the check-in marks the agent's own line");
	assert(marks(rowOf(html, "On it")).length === 0, "an answer is not an ask");
	assert(!html.includes("lunch, anyone?"), "a line that asked nothing in the room stays in the main chat");
	assert(!/live-ask-where[^>]*aria-hidden/.test(html), "a screen reader reads where an ask was said");
});

/** The ask a turn's record opens on, titled `title`, from ann's line 41. */
function askOf(
	title: string,
	line: Partial<Extract<Item, { kind: "chat" }>> | null,
	ignored: readonly string[] = [],
	conv: Conv = room,
): string {
	const entry: TranscriptEntry = {
		id: 1,
		voice: "person",
		label: "Asked",
		title,
		status: "done",
		outlined: false,
		began: 41,
		ended: 41,
		content: "withheld",
		said: ref(41, "ann"),
	};
	const history = line == null
		? []
		: [{ kind: "chat" as const, id: 41, lineId: 41, at: 41, from: "ann", mine: true, text: "", ...line }];
	return onPage(h(Asked, { entry }), conv, history, [], false, ignored);
}
const picture = { id: 7, name: "map.png", mime: "image/png", size: 9, url: "blob:map" };

Deno.test("an ask of files alone shows the files its line carries, and is never blank", () => {
	for (const title of ["map.png", ""]) {
		const held = askOf(title, { attachments: [picture] });
		assert(held.includes('class="attachment-set') && held.includes("blob:map"), held);
		assert(!held.includes("<p"), "the picture stands without the name its record goes by");
		for (const gone of [null, { attachments: [picture], withdrawn: true }]) {
			const html = askOf(title, gone);
			assert(!html.includes("attachment-set"), "a line this page lacks, or one taken back, shows no file");
			assert(html.includes(title === "" ? liveAskedFiles : title), html);
		}
	}
	const both = askOf("where is this?", { text: "where is this?", attachments: [picture] });
	assert(both.includes("where is this?") && both.includes("blob:map"), both);
	const reworded = askOf("where is this?", { attachments: [picture], edited: true });
	assert(reworded.includes("where is this?"), "words taken out of the line later were still asked");
	const leaving = askOf("map.png", { attachments: [picture], withdrawal: "sent" });
	assert(!leaving.includes("blob:map"), "a line on its way out shows no file, as in the conversation");
	const ignored = askOf("map.png", { attachments: [picture], mine: false }, ["ann"]);
	assert(!ignored.includes("attachment-set"), "someone the reader ignores shows no file, which nothing fetches");
	const many = Array.from({ length: 8 }, (_, id) => ({ ...picture, id, name: `${"long".repeat(9)}${id}.png` }));
	const cut = askOf(many.map(({ name }) => name).join(", ").slice(0, 200), { attachments: many });
	assert(!cut.includes("<p"), "names cut at the title's bound are still the files' own");
	// macOS puts a narrow no-break space, three bytes long, in a screenshot's name.
	const shots = Array.from(
		{ length: 6 },
		(_, id) => ({ ...picture, id, name: `Screenshot 2026-12-23 at 9.41.0${id}\u202fAM.png` }),
	);
	const names = shots.map(({ name }) => name).join(", ");
	let title = names;
	while (new TextEncoder().encode(title).length > 200) title = title.slice(0, -1);
	assert(askOf(title, { attachments: shots }).includes("blob:map"), "a cut title is measured as it was cut");
	assertEquals(titleOf({ head: { title: " " } } as Transcript), liveAskedFiles);
	assertEquals(titleOf({ head: { title: "map.png" } } as Transcript), "map.png");
	const said = { attachments: [picture], lineId: undefined, number: 41 };
	assert(askOf("map.png", said, [], direct).includes("blob:map"), "a direct line is found by its number");
	for (const asked of ["old.png", "fix the build"]) {
		const reused = askOf(asked, { attachments: [picture] });
		assert(reused.includes(asked) && !reused.includes("blob:map"), "a room's next line 41 is not the one asked");
	}
	const captioned = askOf("map", { text: "map", attachments: [picture] });
	assert(captioned.includes("<p"), "a caption that begins the file's name is still the words asked");
	assert(!askOf("", { text: "lunch?", attachments: [picture] }).includes("blob:map"), "a blank ask had no words");
	const long = askOf("where", { text: "where\nis this?", attachments: [picture] });
	assert(long.includes("blob:map"), "a title holds only the first line asked");
	const archived = askOf("map.png", { attachments: [picture], lineId: undefined, order: 41, at: 9 });
	assert(archived.includes("blob:map"), "a row read back from an archive is found by its place in the room");
});

Deno.test("a direct session distinguishes asks from its composer and the conversation", () => {
	const html = onPage(opened(ASKED).body, direct, DIRECT_HISTORY);
	assertEquals(marks(html), [
		`direct: ${liveAskedDirect}`,
		`direct-session: ${liveAskedDirectSession}`,
		`schedule: ${liveAskedSchedule}`,
	]);
});

Deno.test("the main chat marks no line with where it asked a session's turn", () => {
	const html = onPage(
		h(Log, {
			conv: room,
			history: ROOM_HISTORY.filter((item) => item.kind !== "chat" || item.place?.kind !== "in"),
			unread: CAUGHT_UP,
			nick: "ann",
			readingEarlier: false,
			hidden: false,
			changing: undefined,
			ignored: new Set<string>(),
		}),
		room,
		ROOM_HISTORY,
	);
	assert(html.includes("look at the build") && marks(html).length === 0, html);
});

Deno.test("before anything asked, a session's lines say so, and say who reads an ask made there", () => {
	const none = thread([]);
	assert(
		onPage(opened(none).body, room, []).includes(`${liveThreadNoTurns} ${liveThreadAskHere("#general")}`),
		"in a room, an ask made in the session is not posted in the room",
	);
	assert(
		onPage(opened(none).body, direct, []).includes(`${liveThreadNoTurns} ${liveThreadAskHere(null)}`),
		"in a direct conversation, it is posted there",
	);
	const ended = onPage(opened(thread([], "closed")).body, room, []);
	assert(
		ended.includes(`>${liveThreadNoTurns}<`),
		"with nothing to write in, the lines say only that nothing was asked",
	);
});

Deno.test("a session that ended or lost contact says where to ask its agent again, in place of the composer", () => {
	for (const status of ["closed", "lost"]) {
		const ended = thread([], status);
		assertEquals(onPage(opened(ended).compose, room, []), "");
		const inRoom = onPage(opened(ended).status, room, []);
		assert(inRoom.includes(liveComposeEnded("builder", "#general")), `${status}, in a room`);
		const inDirect = onPage(opened(ended).status, direct, []);
		assert(inDirect.includes(liveComposeEnded("builder", null)), `${status}, in a direct one`);
	}
	assert(
		!onPage(opened(ASKED).status, room, ROOM_HISTORY).includes("live-compose-ended"),
		"an open one has its field",
	);
});

Deno.test("a retained session names confirmed history loss and tells the reader how to continue", () => {
	const reset = opened(thread([], "reset"));
	const lost = opened(thread([], "lost"));
	for (const conv of [room, direct]) {
		const recovery = liveThreadReset(conv.type === "room");
		assertEquals(onPage(reset.compose, conv, []), "");
		const foot = onPage(reset.status, conv, []);
		assert(foot.includes(liveThreadStatusWords.reset), foot);
		assert(foot.includes(recovery), foot);
		const disconnected = onPage(lost.status, conv, []);
		assert(disconnected.includes(liveThreadStatusWords.lost), disconnected);
		assert(!disconnected.includes(recovery), disconnected);
	}
});

Deno.test("the session's composer takes its own element ids, so the main chat's never repeat on one page", () => {
	const html = onPage(opened(ASKED).compose, room, ROOM_HISTORY);
	const ids = [...html.matchAll(/ id="([^"]+)"/g)].map(([, id]) => id);
	assert(ids.length > 0 && ids.every((id) => id.endsWith("-session")), ids.join(", "));
});

Deno.test("typing is the main stream's, so a room session's composer names no one typing in the room", () => {
	const typing = (html: string) => /<div id="typing[^"]*" class="typing show"[^>]*>([^<]*)</.exec(html)?.[1] ?? "";
	const main = onPage(
		h(Composer, { conv: room }),
		room,
		ROOM_HISTORY,
		["cy"],
	);
	assert(typing(main).includes("cy"), "the main chat's composer names cy");
	assertEquals(typing(onPage(opened(ASKED).compose, room, ROOM_HISTORY, ["cy"])), "");
	assert(
		typing(onPage(opened(ASKED).compose, direct, DIRECT_HISTORY, ["builder"])).includes("builder"),
		"a direct conversation is the session, so its typing stands in the session too",
	);
});

const source = (path: string) => Deno.readTextFileSync(new URL(`../../../../web/ui/${path}`, import.meta.url));

Deno.test("a turn's card wears one look in both views: how work stands is colored only in a status bar", () => {
	const opened = source("styles/live-opened.css");
	assert(!/\.live-opened \.live-progress-mark\[/.test(opened), "no view colors the marks of the lines it holds");
	for (const progress of ["working", "waiting", "done", "failed"]) {
		assert(opened.includes(`.live-status-bar .live-progress-mark[data-progress="${progress}"]`), progress);
	}
});
