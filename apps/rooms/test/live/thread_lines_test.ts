// An agent's session in its dialog is its conversation seen at the bot's
// thread: the conversation's own log draws the thread's lines, the lines that
// asked its turns wherever they were said, and its acts as quiet lines worded
// by their verb, while the main chat leaves the thread's lines out. Stop, an
// answer, and a setting post acts on the line's public link for a reader whose
// copy holds no control, and stop and answers only for the turn's askers.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { createElement as h, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../lib/application_data.ts";
import { THREAD_OPEN_WATCHES, THREAD_STARTING } from "../../lib/live/thread_sample.ts";
import { actBody, actText, type LineAct, type LinePlace } from "../../lib/room/thread_line.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import {
	liveAnswerUnconfirmed,
	liveSettingUnconfirmed,
	liveStopUnconfirmed,
	liveThreadConversationUnavailable,
	liveThreadTurns,
} from "../../lib/text/live_opened.ts";
import { logActLine } from "../../lib/text/log.ts";
import type { RoomsBrowserController } from "../../web/ui/controller/browser.ts";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import { type RoomsSessionController, RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import type { Conv, DmConv, Item, RoomConv } from "../../web/ui/conversation.ts";
import { ensureRoom } from "../../web/ui/store/convs.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";
import { ModalProvider } from "../../web/ui/modal.ts";
import { Log } from "../../web/ui/panes/Log.tsx";
import { Composer } from "../../web/ui/panes/Composer.tsx";
import { Stream } from "../../web/ui/panes/Stream.tsx";
import { LiveOpenedView } from "../../web/ui/live/LiveOpenedView.tsx";
import type { DirectoryDestinationContext, JoinAnswers, JoinResolution } from "../../web/ui/joining.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import { blocksOf } from "../../web/ui/log_blocks.ts";
import { frameOf } from "../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind } from "../../web/ui/live/kind.ts";
import { LiveLineView } from "../../web/ui/live/LiveLineView.tsx";
import { openedKind } from "../../web/ui/live/opened_kinds.ts";
import { type LivePlace, LivePlaceProvider, turnLink } from "../../web/ui/live/place.ts";
import { following, standing, wholeSample as fixtureSample, withHead } from "../../web/ui/live/sample.ts";
import { useStop } from "../../web/ui/live/transcript/Stop.tsx";
import { holdsSetting, setBody } from "../../web/ui/live/thread/Settings.tsx";
import { answerAct } from "../../web/ui/live/transcript/Request.tsx";
import { liveKind } from "../../web/ui/live/kinds.ts";
import { type ConversationSettings, ConversationSettingsContext } from "../../web/ui/panes/conversation_settings.ts";
import { sendControlsFor } from "../../web/ui/send_controls.ts";
import { postAct } from "../../web/ui/session/managed/act.ts";
import type { ManagedRoomsSession, Sending } from "../../web/ui/session/managed/session.ts";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { registrationId } from "../support/registration.ts";
import { dirId } from "../../web/ui/directory.ts";
import { useAct, waitForActConfirmation } from "../../web/ui/live/act.ts";
import type { ControlPress } from "../../web/ui/live/control.tsx";
import { useLinePlace } from "../../web/ui/live/place.ts";
import { newestTurns } from "../../web/ui/live/ConversationSessions.tsx";
import { initializeApplication } from "../support/application.ts";
import { assert, assertEquals } from "../assert.ts";

await initializeApplication();

const PUBLIC = "public-turn-link";
const ANN = "a".repeat(32);
const wholeSample = withHead(fixtureSample, { room_askers: [ANN] });
const home = dirId("127.0.0.1:1");
const room = ((): RoomConv => {
	const projection = new PageProjection();
	try {
		return { ...ensureRoom(projection, home, "general"), membership: "joined", membershipKind: "participant" };
	} finally {
		projection.dispose();
	}
})();
const direct: DmConv = {
	type: "dm",
	id: "builder",
	persistId: "dm-builder",
	key: "dm:builder",
	dir: home,
	peerRegistrationId: registrationId(7),
	line: "live",
};
/** The word the sample thread names. */
const WORD = "0123456789abcdef0123456789abcdef";
const inThread: LinePlace = { kind: "in", word: WORD };

/** The managed viewer a composer reads its draft's standing from: it holds
 * no failure. */
const viewer = fakeHandle<ManagedRoomsSession>({
	subscribe: () => () => {},
	drafts: fakeHandle<ManagedRoomsSession["drafts"]>({ failure: () => undefined }),
	following: fakeHandle<ManagedRoomsSession["following"]>({
		want: () => () => {},
		subscribe: () => () => {},
		// The turn names the sample thread, and the thread names its word.
		read: (wanted) =>
			wanted.under.length === 0
				? following(withHead(wholeSample, { within: { kind: THREAD_KIND, reference: 1 } }))
				: { phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
	}),
});

/** A line `from` said, as the reader `reader` holds it. */
function line(id: number, from: string, text: string, more: Partial<Extract<Item, { kind: "chat" }>> = {}): Item {
	return { kind: "chat", id, from, text, mine: from === "ann", at: id, lineId: id, ...more };
}

const act = (verb: LineAct["verb"], body: string): LineAct => ({ on: PUBLIC, verb, body: actBody(body) });

// ann and bo asked the sample's first turn in the main stream (lines 41 and
// 42), builder answered on line 43 and opened its thread there, and the
// thread holds what was said and done in it since.
const HISTORY: readonly Item[] = [
	line(41, "ann", "look at the build"),
	line(42, "bo", "and the tests"),
	line(43, "builder", "On it", { place: { kind: "opens", word: WORD } }),
	line(44, "cy", "lunch, anyone?"),
	line(45, "bo", "try the other branch", { place: inThread }),
	line(46, "ann", "and keep it short", { place: inThread }),
	line(47, "ann", "", { place: inThread, act: act("stop", "") }),
	line(48, "bo", "", { place: inThread, act: act("set", '{"id":"model","value":"sonnet"}') }),
	line(49, "ann", "", { place: inThread, act: act("answer", '{"entry":8,"answer":{"choice":0,"text":""}}') }),
];

const settings: ConversationSettings = {
	canInteract: true,
	nick: "ann",
	liveRooms: new Map(),
	reachable: new Set(),
	composerEnabled: true,
	composerPhase: "connected",
	composerAvailability: "",
	ignored: new Set(),
	sendControls: sendControlsFor("local"),
	Log,
	Composer,
	mobile: false,
};

function kindOf(word: string): LiveKind {
	const kind = openedKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}
const settles: LiveCall = () => Promise.resolve("");

function lineKind(word: string) {
	const kind = liveKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}

/** `node` drawn on a page whose conversation holds `history`, at `place`,
 * with `session` posting what the page posts. */
function onPage(
	node: ReactNode,
	place: LivePlace | null,
	history: readonly Item[] = HISTORY,
	session: Partial<RoomsSessionController> = {},
	canPost = true,
): string {
	const projection = new PageProjection();
	projection.set({
		convs: new Map<string, Conv>([[room.key, room], [direct.key, direct]]),
		histories: new Map([[place?.conv ?? room.key, history]]),
		managedAccess: {
			status: "active",
			effective: { permissions: canPost ? ["observeWorkspace", "interactWorkspace"] : ["observeWorkspace"] },
		},
	});
	projection.api.getInitialState = projection.api.getState;
	try {
		return renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({}) },
					h(
						RoomsSessionProvider,
						{ value: fakeHandle<RoomsSessionController>(session) },
						h(
							ConversationSettingsContext.Provider,
							{ value: settings },
							h(
								ManagedSessionProvider,
								{ value: viewer },
								h(ModalProvider, null, h(LivePlaceProvider, { value: place }, node)),
							),
						),
					),
				),
			),
		);
	} finally {
		projection.dispose();
	}
}

const at = (reader: string): LivePlace => ({
	poster: "builder",
	room: "#general",
	reader,
	seatAuthor: reader.toLowerCase() === "ann" ? ANN : "b".repeat(32),
	conv: room.key,
	line: PUBLIC,
});

/** The session's view of the conversation, read by `reader`. */
function threadLines(reader = "ann", history: readonly Item[] = HISTORY): string {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	return onPage(frame.reading.opened.body, at(reader), history);
}

Deno.test("a session opens retained turns missing from the reader's conversation history", () => {
	const state = THREAD_OPEN_WATCHES;
	const turn = frameOf(kindOf(TRANSCRIPT_KIND), following(wholeSample), settles);
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state }, calls: true },
		settles,
		{
			draws: () => true,
			useStanding: () => turn,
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
			useStanding: () => ({ form: "note", note: "Host refused the turn", retry: true }),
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
		Deno.readTextFileSync(new URL("../../web/ui/live/thread/ThreadView.tsx", import.meta.url))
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

Deno.test("each composer's band follows the region its conversation scrolls in, outside it", () => {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: false },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	const compose = onPage(frame.reading.opened.compose, at("bo"));
	const view = onPage(h(LiveOpenedView, { frame, onRetry: () => {} }), at("bo"));
	const lines = view.indexOf('<div class="live-scroll"');
	assert(lines >= 0, "the session's lines scroll in a region");
	assert(
		view.startsWith('<div class="scroll-foot">', divEnd(view, lines)),
		"the session's band is the next sibling of the region its lines scroll in, not inside it",
	);
	assert(view.includes(`${compose}</div></div>`), "and its composer ends the band and the record");
	const composer = h(Composer, {
		canInteract: true,
		conv: room,
		nick: "bo",
		liveRooms: new Map(),
		reachable: new Set<string>(),
		mobile: false,
		enabled: true,
		phase: "connected",
		availability: "",
		keepLatestInView: () => {},
	});
	const page = onPage(
		h(Stream, {
			...settings,
			conv: room,
			nick: "bo",
			join: fakeHandle<JoinAnswers>({}),
			joinResolution: fakeHandle<JoinResolution>({}),
			dirs: new Map(),
			directoryContext: fakeHandle<DirectoryDestinationContext>({}),
		}),
		at("bo"),
	);
	const region = page.indexOf('<div class="log-scroll"');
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
	const ui = new URL("../../web/ui/", import.meta.url);
	for (const entry of Deno.readDirSync(ui)) {
		if (!entry.isFile || !/\.(css|tsx?)$/.test(entry.name)) continue;
		const text = Deno.readTextFileSync(new URL(entry.name, ui));
		assert(!text.includes("--composer-h"), `${entry.name} holds no page-wide composer height`);
	}
	for (const entry of Deno.readDirSync(new URL("composer/", ui))) {
		const text = Deno.readTextFileSync(new URL(`composer/${entry.name}`, ui));
		assert(!text.includes("documentElement"), `composer/${entry.name} writes nothing on the page's root`);
	}
});

Deno.test("an act line draws as one quiet line worded by its verb", () => {
	const html = threadLines();
	for (
		const words of [
			logActLine("ann", "stop"),
			logActLine("bo", "set", { name: "Model", value: "Sonnet" }),
			logActLine("ann", "answer"),
		]
	) {
		assert(html.includes(`<div class="sys notice"><span class="sys-line">${words}</span></div>`), words);
	}
	assertEquals(logActLine("ann", "stop"), "ann asked to stop the turn");
	assertEquals(logActLine("ann", "answer"), "ann posted an answer");
	assertEquals(logActLine("bo", "set", { name: "Model", value: "Sonnet" }), "bo asked to set Model to Sonnet");
});

/** The turn's line, read by `reader`, with no stop in the copy. The line
 * holds the brief copy, which keeps only the newest steps, so no line that
 * asked: who asked is the whole copy's to say. */
function turnLine(reader: string): string {
	const whole = withHead(wholeSample, { stop: null, progress: "working" });
	const brief = { ...whole, entries: whole.entries.filter((entry) => entry.voice !== "person") };
	const frame = frameOf(lineKind(TRANSCRIPT_KIND), following(brief), settles);
	return onPage(
		h(LiveLineView, { frame, words: "words", hasText: true, onOpen: () => {}, onRetry: () => {} }),
		at(reader),
	);
}

Deno.test("stop shows to the turn's asker as its mark, and not to another member", () => {
	const stop = `aria-label="Stop: ${wholeSample.head.title}"`;
	assert(turnLine("ann").includes(stop), "ann's line asked the turn, so their mark on its card stops it");
	assert(turnLine("ANN").includes(stop), "display spelling does not change the seat");
	assert(!turnLine("bo").includes(stop) && !turnLine("bo").includes("live-stop"), "bo only watches it");
});

/** What `postAct` says to post `act` in `row` under the bot builder. */
async function posted(row: Conv, thread: string | null, act: LineAct): Promise<unknown[]> {
	const said: unknown[][] = [];
	const press: ManagedRoomsSession["press"] = async (_operation, prepare) => {
		await prepare(fakeHandle<Sending>({
			command: (...asked) => {
				said.push(asked);
				return Promise.reject(new Error("held"));
			},
		}));
		throw new Error("the command settles the press");
	};
	await postAct(fakeHandle<ManagedRoomsSession>({ press }), row, thread, act).catch((error) => {
		if (!(error instanceof Error) || error.message !== "held") throw error;
	});
	assertEquals(said.length, 1);
	assertEquals(said[0][0], "say");
	const args = said[0][1];
	assert(Array.isArray(args), "the say carries its arguments");
	return args;
}

Deno.test("an act posts as a line on the line's public link, into the bot's thread in a room", async () => {
	const set = act("set", '{"id":"model","value":"sonnet"}');
	const inRoom = await posted(room, WORD, set);
	assertEquals(inRoom.slice(0, 4), [room.persistId, "", "[]", ""]);
	assertEquals(JSON.parse(String(inRoom[4])), [PUBLIC, "set", set.body]);
	assertEquals(actText(set.body), '{"id":"model","value":"sonnet"}');
	assertEquals(inRoom[5], `in:${WORD}`, "an act in a room goes to the bot's thread");
	const inDirect = await posted(direct, null, set);
	assertEquals(inDirect[0], direct.persistId);
	assertEquals(inDirect[5], "", "a direct conversation is itself the thread");
	const refused = await posted(room, null, set).then(() => null, (error: unknown) => error);
	assert(
		refused instanceof LocalRefusal && refused.code === "local-thread-not-open",
		"an act in a room with no thread word is refused",
	);
});

/** The act press a reader at `place` gets for `verb`, with `session` posting. */
function actPress(
	verb: LineAct["verb"],
	place: LivePlace | null,
	session: Partial<RoomsSessionController>,
	confirms?: (taken: string) => boolean,
): ControlPress | null {
	const held: { press: ControlPress | null } = { press: null };
	function Probe() {
		held.press = useAct(verb, true, undefined, confirms);
		return null;
	}
	function Placed() {
		const at = useLinePlace("builder", room.key, PUBLIC);
		return h(LivePlaceProvider, { value: place ?? at }, h(Probe));
	}
	onPage(h(Placed), at("bo"), HISTORY, session);
	return held.press;
}

Deno.test("the turn chosen in a session resolves its own public transcript line", () => {
	const history = [
		line(43, "builder", "Older turn", { links: [[TRANSCRIPT_KIND, "older"]] }),
		line(50, "builder", "Newer turn", { number: 7, links: [[TRANSCRIPT_KIND, "newer"]] }),
		line(51, "lookalike", "Other line", { number: 7, links: [[TRANSCRIPT_KIND, "other"]] }),
	];
	assertEquals(turnLink(history, { id: 50, from: "builder", at: 50 }, true), "newer");
	assertEquals(turnLink(history, { id: 99, from: "builder", at: 50 }, true), undefined);
	assertEquals(turnLink(history, { id: 50, from: "builder", at: 50 }, false), undefined);
	assertEquals(turnLink(history, { id: 7, from: "builder", at: 50 }, false), "newer");
	const ref = { id: 50, from: "builder", at: 50 };
	assertEquals(turnLink([], ref, true, "newer"), "newer");
	assertEquals(turnLink(history, ref, true, "other"), undefined);
	const withdrawn = line(50, "builder", "Newer turn", { withdrawn: true });
	assertEquals(turnLink([...history, withdrawn], ref, true, "newer"), undefined);
	assertEquals(turnLink(history, { ...ref, from: "lookalike" }, true, "other"), undefined);
});

Deno.test("a room turn can post Stop through its original line before its session exists", async () => {
	const lineThread = "f".repeat(32);
	const calls: unknown[][] = [];
	const press = actPress("stop", { ...at("ann"), lineThread }, {
		act: (...posted) => {
			calls.push(posted);
			return Promise.resolve();
		},
	});
	assert(press != null, "the queued turn can post Stop before the session is linked");
	const stopped = press.run("");
	press.cancel();
	await stopped;
	assertEquals(calls, [[room.key, act("stop", ""), lineThread]]);
});

Deno.test("a turn's asker holds its stop while it runs, and a turn that ended holds none", () => {
	const asker: LivePlace = { ...at("bo"), room: null, conv: direct.key };
	const stopOf = (progress: Parameters<typeof standing>[1]) => {
		const held: { press: ControlPress | null } = { press: null };
		function Probe() {
			held.press = useStop(standing(withHead(wholeSample, { stop: null }), progress), null);
			return null;
		}
		onPage(h(LivePlaceProvider, { value: asker }, h(Probe)), asker, HISTORY, { act: () => Promise.resolve() });
		return held.press;
	};
	assert(stopOf("working") != null, "the asker stops a working turn by an act");
	assert(stopOf("idle") != null, "and one whose answer left work running");
	assertEquals(stopOf({ closed: "done" }), null, "an ended turn has nothing to stop");
});

Deno.test("a posted control reports when confirmation is missing", async () => {
	for (
		const [verb, message] of [
			["answer", liveAnswerUnconfirmed],
			["stop", liveStopUnconfirmed],
			["set", liveSettingUnconfirmed],
		] as const
	) {
		assertEquals(await waitForActConfirmation(new AbortController().signal, verb, 0), message);
	}

	const closing = new AbortController();
	const waiting = waitForActConfirmation(closing.signal, "answer");
	closing.abort();
	assertEquals(await waiting, undefined);
	assertEquals(await waitForActConfirmation(closing.signal, "stop"), undefined);
});

Deno.test("a turn's asker answers its question by an act on its step, and another member only reads it", () => {
	// A member's share shows no control, so the question's step is all a copy
	// names it by.
	const entries = wholeSample.entries.map((entry) =>
		typeof entry.content === "object" && "request" in entry.content.body
			? { ...entry, content: { body: { request: { ...entry.content.body.request, control: null } } } }
			: entry
	);
	const frame = frameOf(kindOf(TRANSCRIPT_KIND), following({ ...wholeSample, entries }), settles);
	if (frame.form !== "reading") throw new Error("the turn reads");
	const body = frame.reading.opened.body;
	const read = (reader: string) => onPage(body, at(reader), HISTORY, { act: () => Promise.resolve() });
	assert(read("ann").includes('data-size="small">Yes</button>'), "ann asked the turn, so they answer its question");
	assert(!read("bo").includes("Yes</button>"), "bo did not ask it, so they read it waiting");
	assertEquals(JSON.parse(answerAct(8, '{"choice":0,"text":""}')), { entry: 8, answer: { choice: 0, text: "" } });
	const approvals = entries.map((entry) => entry.label === "question" ? { ...entry, label: "approval" } : entry);
	const approval = frameOf(kindOf(TRANSCRIPT_KIND), following({ ...wholeSample, entries: approvals }), settles);
	if (approval.form !== "reading") throw new Error("the turn reads");
	assert(
		!onPage(approval.reading.opened.body, at("ann"), HISTORY, { act: () => Promise.resolve() }).includes(
			"Yes</button>",
		),
		"the asker reads an approval but cannot answer it",
	);
});

Deno.test("every member's settings stay open in the session's view, and a change posts a set act", async () => {
	const frame = frameOf(
		kindOf(THREAD_KIND),
		{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_WATCHES }, calls: true },
		settles,
	);
	if (frame.form !== "reading") throw new Error("the thread reads");
	const html = onPage(frame.reading.opened.settings, at("bo"));
	assert(html.includes('aria-haspopup="menu"') && html.includes('role="switch"'), html);
	assert(!html.includes("disabled"), "a member whose copy holds no control still changes the settings");
	const observing = onPage(frame.reading.opened.settings, at("bo"), HISTORY, {}, false);
	assert(!observing.includes('role="switch"') && !observing.includes('aria-haspopup="menu"'), observing);
	const acts: unknown[][] = [];
	const press = actPress("set", at("bo"), {
		act: (...asked) => {
			acts.push(asked);
			return Promise.resolve();
		},
	});
	assert(press != null, "a member may change a setting");
	await press.run('{"id":"model","value":"sonnet"}');
	assertEquals(acts, [[room.key, act("set", '{"id":"model","value":"sonnet"}'), WORD]]);
});

Deno.test("a setting press keeps one posted act and settles on the observed value", async () => {
	let current = "small";
	let acknowledge!: () => void;
	const posted = new Promise<void>((resolve) => acknowledge = resolve);
	const acts: unknown[][] = [];
	const press = actPress("set", at("bo"), {
		act: (...asked) => {
			acts.push(asked);
			return posted;
		},
	}, (body) => holdsSetting([{ id: "model", name: "Model", value: { choice: { current, choices: [] } } }], body));
	assert(press != null, "the member has the settings press");
	await press.run(setBody("model", "small"));
	assertEquals(acts.length, 0, "the selected value is already current");

	const requested = setBody("model", "large");
	const changing = press.run(requested);
	assert(press.busy, "the setting stays pending during the post");
	assert(changing === press.run(setBody("model", "other")), "a rapid press does not send another act");
	current = "large";
	acknowledge();
	await changing;
	assert(!press.busy, "the observed setting releases the controls");
	assertEquals(press.why, "");

	const other = setBody("model", "other");
	const unconfirmed = press.run(other);
	try {
		await Promise.race([unconfirmed, new Promise<void>((resolve) => setTimeout(resolve, 0))]);
		assert(press.busy, "posting alone leaves a setting change pending");
		assert(unconfirmed === press.run(requested), "a press while waiting for confirmation cannot send an act");
	} finally {
		press.cancel();
		await unconfirmed;
	}
	assertEquals(acts, [[room.key, act("set", requested), WORD], [room.key, act("set", other), WORD]]);
});

Deno.test("the chip row fills after a reload from history alone, from agent lines in the main stream and the thread", () => {
	const projection = new PageProjection();
	try {
		const turn = (id: number, from: string, link: string, place?: LinePlace) =>
			line(id, from, "", { links: [[TRANSCRIPT_KIND, link]], ...(place == null ? {} : { place }) });
		// A reloaded page holds the lines its archive restored and nothing the
		// page was handed while it ran.
		const restored: Item[] = [
			turn(50, "builder", "builder-first", { kind: "opens", word: WORD }),
			turn(51, "editor", "editor-first"),
			line(52, "ann", "and again", { place: inThread }),
			turn(53, "builder", PUBLIC, inThread),
		];
		projection.set({ convs: new Map([[room.key, room]]), histories: new Map([[room.key, restored]]) });
		assertEquals(newestTurns(projection.get(), room.key), `builder\t${PUBLIC}\neditor\teditor-first`);
	} finally {
		projection.dispose();
	}
});
