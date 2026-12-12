// The agent session a turn runs in. The turn's opened view draws it as a
// chip under the title that opens it. The session's own view is named by its
// bot and room and carries the harness and settings under the title. Its
// lines and composer are the conversation's (thread_lines_test.ts). The
// thread stands as a fixed frame, so these hold what each view makes of it.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TERMINAL_KIND, THREAD_KIND, TRANSCRIPT_KIND } from "../../lib/application_data.ts";
import { parseThread } from "../../lib/live/thread.ts";
import type { TranscriptEntry } from "../../lib/live/transcript.ts";
import {
	THREAD_CLOSED,
	THREAD_OPEN_OPERATES,
	THREAD_OPEN_WATCHES,
	THREAD_STARTING,
} from "../../lib/live/thread_sample.ts";
import {
	liveContextMeasures,
	liveContextShort,
	liveContextUsed,
	liveOpenedFallback,
	liveSessionTitle,
	liveThreadStatusWords,
	liveWaitingOnAskers,
	liveWaitingOnYou,
} from "../../lib/text/live.ts";
import { liveAnswerOpen, liveContextTokens, liveSettingNamed, liveSettingOn } from "../../lib/text/live_opened.ts";
import { type Frame, frameOf } from "../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind, LiveUnder } from "../../web/ui/live/kind.ts";
import { openedKind } from "../../web/ui/live/opened_kinds.ts";
import { openedClass } from "../../web/ui/live/OpenedCard.tsx";
import { LiveOpenedView, openedHead } from "../../web/ui/live/LiveOpenedView.tsx";
import { setBody, Setting } from "../../web/ui/live/thread/Settings.tsx";
import { ActionRun } from "../../web/ui/async_action.ts";
import { askedTurn } from "../../web/ui/live/act.ts";
import { askedAs } from "../../web/ui/live/transcript/Asked.tsx";
import {
	type PublishedSelection,
	publishedSelectionAt,
	publishedSession,
	sessionListsTurn,
} from "../../web/ui/live/transcript/PublishedWithin.tsx";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { offered, standingRow, SuggestRow, takesRow, useSuggest } from "../../web/ui/Suggest.tsx";
import { contextPercent } from "../../web/ui/live/thread/context.ts";
import { type LivePlace, LivePlaceProvider } from "../../web/ui/live/place.ts";
import { following, standing, wholeSample, withHead } from "../../web/ui/live/sample.ts";
import type { Opened, Wanted } from "../../web/ui/session/managed/following.ts";
import type { Item } from "../../web/ui/conversation.ts";
import { invariant } from "../../lib/invariant.ts";
import { fmtTime } from "../../web/ui/text.ts";
import { initializeApplication } from "../support/application.ts";
import { withEntries } from "../support/live_view.ts";
import { assert, assertEquals } from "../assert.ts";
import { menuEscape } from "../../web/ui/Menu.tsx";
import { PageProjection } from "../../web/ui/store/projection.ts";
import { RoomsProjectionProvider } from "../../web/ui/hooks.ts";

await initializeApplication();

function kindOf(word: string): LiveKind {
	const kind = openedKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}
const transcript = kindOf(TRANSCRIPT_KIND);
const thread = kindOf(THREAD_KIND);
const settles: LiveCall = () => Promise.resolve("");
const noop = () => {};

/** A view that reaches the thread as `state` and draws nothing else beneath
 * the turn, and records which thread it was asked for. */
function reaching(state: string | null, asked: Opened[] = [], calls = false): LiveUnder {
	return {
		draws: () => true,
		useStanding: (opened) => {
			if (opened.kind !== THREAD_KIND) return null;
			asked.push(opened);
			return state == null
				? null
				: frameOf(thread, { phase: "following", copy: { revision: "1", state }, calls }, settles);
		},
		open: noop,
	};
}

const ANN = "a".repeat(32);
const linked = withHead(wholeSample, { within: { kind: THREAD_KIND, reference: 9 } });

Deno.test("a late session publication opens only from its own original timeline turn", () => {
	const thread = parseThread(THREAD_OPEN_WATCHES);
	assert(thread != null, "the session sample reads");
	const link = thread.turns[0]?.actLink;
	const word = thread.word;
	assert(link != null && word != null, "the first turn has an original room line");
	const turn: Wanted = { kind: TRANSCRIPT_KIND, link, depth: "whole", under: [] };
	const row = { kind: THREAD_KIND, word, link: "session", author: "bot seat", nick: "builder" };
	const place = { conv: "c", room: "#garden", reader: "ann", poster: row.nick, line: link, lineThread: word };
	const publications = { conversation: "c", rows: [row] };
	const line: Item = {
		kind: "chat",
		id: 43,
		lineId: 43,
		number: 43,
		from: row.nick,
		text: "",
		mine: false,
		at: 43,
		links: [[TRANSCRIPT_KIND, link]],
	};
	assertEquals(publishedSession(publications, place, turn), row);
	assert(sessionListsTurn(thread, word, [line], link), "the session names the posted transcript");
	assert(!sessionListsTurn(thread, word, [{ ...line, withdrawn: true }], link), "withdrawal removes the fallback");
	assert(!sessionListsTurn(thread, word, [], link), "the original line must still be present");
	assertEquals(publishedSession(publications, { ...place, lineThread: "other" }, turn), null);

	const route = { session: fakeHandle<ManagedRoomsSession>({}), key: "room seat before reconnect" };
	const selected: PublishedSelection = {
		place: { ...place, line: row.link, lineThread: undefined, thread: word },
		turn: link,
		route,
		wanted: { ...turn, kind: THREAD_KIND, link: row.link },
	};
	assert(!sessionListsTurn({ ...thread, turns: [] }, word, [line], link), "the old turn ages out of the session");
	assert(publishedSelectionAt(selected, turn, place, route) === selected, "the opened view keeps its original watch");
	assertEquals(publishedSelectionAt(selected, { ...turn, link: "another turn" }, place, route), null);
	assertEquals(publishedSelectionAt(selected, turn, { ...place, conv: "another room" }, route), null);
	assertEquals(publishedSelectionAt(selected, turn, place, { ...route, key: "next room seat" }), null);
	assertEquals(publishedSelectionAt(selected, turn, place, { ...route, session: fakeHandle({}) }), null);

	const direct = { ...row, word: null };
	const dm = { ...place, room: null, lineThread: undefined };
	const directPublications = { conversation: "c", rows: [direct] };
	assertEquals(publishedSession(directPublications, dm, turn), direct);
	assert(sessionListsTurn({ ...thread, word: null }, null, [line], link), "the DM session names the original line");
	assertEquals(
		publishedSession(directPublications, { ...dm, thread: null }, turn),
		null,
		"a resumed DM stays detached",
	);
	assertEquals(publishedSession({ ...directPublications, conversation: "old" }, dm, turn), null);
});

function opened(value = linked, under: LiveUnder | null = reaching(THREAD_OPEN_OPERATES)): string {
	const frame = frameOf(transcript, following(value, "1", false), settles, under);
	return renderToStaticMarkup(createElement(LiveOpenedView, { frame, onRetry: noop }));
}

/** `opened`, drawn inside a line's place. */
function inPlace(place: LivePlace, value = linked): string {
	const frame = frameOf(transcript, following(value, "1", false), settles, reaching(THREAD_OPEN_OPERATES));
	return renderToStaticMarkup(
		createElement(LivePlaceProvider, { value: place }, createElement(LiveOpenedView, { frame, onRetry: noop })),
	);
}

/** The opened view's top line beside the dismiss, where a turn that ran in
 * no session the view reaches names its producer. */
function head(
	value = linked,
	under: LiveUnder | null = reaching(THREAD_OPEN_OPERATES),
): string {
	const { settings } = openedHead(frameOf(transcript, following(value, "1", false), settles, under));
	return renderToStaticMarkup(createElement("div", null, settings));
}

/** The opened view's status line, where a turn names the session it ran in at
 * the right end, drawn inside `place` when one is given. */
function status(
	value = linked,
	under: LiveUnder | null = reaching(THREAD_OPEN_OPERATES),
	place: LivePlace | null = null,
): string {
	const frame = frameOf(transcript, following(value, "1", false), settles, under);
	invariant(frame.form === "reading", "the turn reads");
	const bar = frame.reading.opened.status;
	return renderToStaticMarkup(
		place == null ? createElement("div", null, bar) : createElement(LivePlaceProvider, { value: place }, bar),
	);
}

/** What a status line draws from its session chip on. */
function within(html: string): string {
	return html.slice(html.indexOf('class="live-within"'));
}

const STATUS = 'class="live-status-bar live-session-status"';

function foot(html: string): string {
	return html.slice(html.indexOf(STATUS));
}

Deno.test("every generated thread reads back, and its controls follow the share", () => {
	for (const state of [THREAD_OPEN_OPERATES, THREAD_OPEN_WATCHES, THREAD_STARTING, THREAD_CLOSED]) {
		assert(parseThread(state) != null, state);
	}
	assert(parseThread(THREAD_OPEN_OPERATES)?.control != null, "the operator's share shows the control");
	assertEquals(parseThread(THREAD_OPEN_WATCHES)?.control, null);
	assertEquals(parseThread(THREAD_CLOSED)?.control, null, "an ended thread holds no control");
	assertEquals(thread.read(THREAD_CLOSED, null, null)?.stands, liveThreadStatusWords.closed);
	assertEquals(parseThread(JSON.stringify({ ...JSON.parse(THREAD_STARTING), extra: 1 })), null);
});

Deno.test("a turn draws its session as a chip at its status line's right end, named where its line stands", () => {
	const asked: Opened[] = [];
	const line = status(linked, reaching(THREAD_OPEN_OPERATES, asked));
	const chip = within(line);
	const sessions = asked.filter((at) => at.kind === THREAD_KIND);
	assert(sessions.length > 0, "the view follows the thread");
	assert(sessions.every((at) => at.number === 9), "the head's link names the thread");
	assert(
		line.indexOf('class="live-work"') < line.indexOf('class="live-within"'),
		"the chip stands after the ring and its words, opposite them",
	);
	const top = head(linked);
	assert(!top.includes("live-within") && !top.includes("live-producer"), "the top line keeps only the dismiss");
	const html = opened(linked);
	assert(!chip.includes("data-dim"), chip);
	assert(chip.includes('class="live-chip" aria-haspopup="dialog"'), chip);
	assert(chip.includes(`>${liveContextShort(31)}</span>`), chip);
	assert(chip.includes(`title="${liveContextTokens(61_400, 200_000)}"`), chip);
	assert(chip.includes('class="live-chip-name">Claude Code<'), "outside a line the session goes by its harness");
	const inRoom = status(linked, undefined, { poster: "editor", room: "#general", reader: "" });
	assert(inRoom.includes(`class="live-chip-name">${liveSessionTitle("editor", "#general")}<`), inRoom);
	const inDm = status(linked, undefined, { poster: "editor", room: null, reader: "" });
	assert(inDm.includes('class="live-chip-name">editor<'), "a direct message names the session by its bot alone");
	assert(!foot(html).includes("live-context"), "the turn's foot leaves context use to the session");
	assert(!chip.includes("Opus"), "settings change only in the session's own view");
});

Deno.test("a session chip holds its place before the copy, and a turn with no session draws none", () => {
	const waiting = status(linked, reaching(null));
	assert(waiting.includes('class="live-within"'), "the place is held before the thread's copy arrives");
	assert(!waiting.includes("live-chip"), "nothing opens before the copy arrives");
	for (const [value, under] of [[wholeSample, reaching(THREAD_OPEN_OPERATES)], [linked, null]] as const) {
		assert(!status(value, under).includes("live-within"), "no thread is reached, so nothing is drawn for it");
		assert(head(value, under).includes('class="live-producer"'), "the top line names who did the work instead");
	}
	assert(within(status(linked, reaching(THREAD_CLOSED))).includes("data-dim"), "an ended session dims its chip");
	const unread: Frame[] = [{ form: "gone" }, { form: "note", note: "out of reach", retry: true }];
	for (const frame of unread) {
		const held: LiveUnder = { draws: () => true, useStanding: () => frame, open: noop };
		assert(!status(linked, held).includes("live-within"), `a ${frame.form} session leaves no empty place`);
	}
});

Deno.test("a publication fills the session chip only on a closed turn without its own link", () => {
	const text = "Published agent session";
	const under = { ...reaching(THREAD_OPEN_OPERATES), sessionFallback: text };
	assert(!status(standing(wholeSample, "working"), under).includes(text), "active turns keep their native path");
	assert(
		status(standing(wholeSample, { closed: "done" }), under).includes(text),
		"a closed turn can open the late publication",
	);
	assert(!status(standing(linked, { closed: "done" }), under).includes(text), "the turn's own link still wins");
});

Deno.test("a session chip is named by the words it shows, with its figure said in full", () => {
	const chip = within(status(linked, undefined, { poster: "editor", room: "#general", reader: "" }));
	assert(!chip.includes("aria-label"), "the name a reader hears is the name they see");
	assert(chip.includes('class="live-chip-figure" title='), chip);
	assert(chip.includes('aria-hidden="true">31%</span>'), "the short figure is not said");
	assert(chip.includes(`<span class="unseen">, ${liveContextUsed(31)}</span>`), chip);
	const ended = status(linked, reaching(THREAD_CLOSED));
	assert(ended.includes(`, ${liveThreadStatusWords.closed}</span>`), "an ended session says so");
});

Deno.test("context use reads 100 only when full and 1 once any is used", () => {
	const at = (used: number, size: number) => contextPercent({ used, size });
	assertEquals(at(0, 200_000), 0);
	assertEquals(at(1, 200_000), 1);
	assertEquals(at(61_400, 200_000), 31);
	assertEquals(at(199_500, 200_000), 99);
	assertEquals(at(200_000, 200_000), 100);
	assertEquals(at(250_000, 200_000), 100);
	assertEquals(at(5, 0), null);
});

Deno.test("a change names the setting and the value it takes, as the thread's verb reads it", () => {
	assertEquals(JSON.parse(setBody("model", "sonnet")), { id: "model", value: "sonnet" });
	assertEquals(JSON.parse(setBody("thinking", false)), { id: "thinking", value: false });
});

/** The foot of the thread's own view with no composer under it, as a copy
 * outside a line draws it. */
function threadFoot(
	state = THREAD_OPEN_OPERATES,
	calls = true,
	under: LiveUnder | null = null,
	place: LivePlace | null = null,
): string {
	const frame = frameOf(thread, { phase: "following", copy: { revision: "1", state }, calls }, settles, under);
	if (frame.form !== "reading") throw new Error("the thread reads");
	const projection = new PageProjection();
	projection.api.getInitialState = projection.api.getState;
	try {
		return renderToStaticMarkup(
			createElement(
				RoomsProjectionProvider,
				{ value: projection },
				createElement(LivePlaceProvider, { value: place }, frame.reading.opened.status),
			),
		);
	} finally {
		projection.dispose();
	}
}

/** What the session's head holds beside its title: its harness and settings. */
function settingsOf(state: string, calls: boolean): string {
	const frame = frameOf(thread, { phase: "following", copy: { revision: "1", state }, calls }, settles);
	if (frame.form !== "reading") throw new Error("the thread reads");
	return renderToStaticMarkup(openedHead(frame).settings);
}

Deno.test("the opened head holds a name until the object reads, then takes its title", () => {
	const held = openedHead(frameOf(thread, null, settles));
	assertEquals(held.title, liveOpenedFallback);
	assertEquals(held.settings, undefined);
	const read = openedHead(
		frameOf(
			thread,
			{ phase: "following", copy: { revision: "1", state: THREAD_OPEN_OPERATES }, calls: false },
			settles,
		),
	);
	assert(read.title !== liveOpenedFallback && read.title != null, "a session that reads is named by its own title");
});

Deno.test("Escape in a settings menu closes the menu and leaves the session's dialog open", () => {
	const kept: string[] = [];
	const key = (key: string) => ({
		key,
		preventDefault: () => kept.push(`${key}: kept from the dialog`),
		stopPropagation: () => kept.push(`${key}: kept from the page`),
	});
	assert(menuEscape(key("Escape")), "Escape closes the menu");
	assert(!menuEscape(key("ArrowDown")), "an arrow walks the menu");
	assertEquals(kept, ["Escape: kept from the page", "Escape: kept from the dialog"]);
});

Deno.test("a session's view names its harness and settings beside its title, and its context at its foot", () => {
	const line = settingsOf(THREAD_OPEN_OPERATES, false);
	assert(line.includes("<span>Claude Code</span>"), line);
	const model = `<span title="Model"><span class="unseen">${liveSettingNamed("Model")}</span>Opus</span>`;
	assert(line.includes(model), line);
	assert(line.includes(`<span title="Thinking">${liveSettingOn("Thinking")}</span>`), line);
	const used = threadFoot(THREAD_OPEN_OPERATES, false);
	assert(
		used.includes(`31%<span class="live-context-words">${liveContextMeasures}</span>`),
		"the figure, then what it measures, in words a phone may leave to a screen reader",
	);
	assertEquals(`31%${liveContextMeasures}`, liveContextUsed(31));
	assert(!used.includes("live-producer"), "the title names whose session it is, so the foot does not");
	assert(used.includes(liveThreadStatusWords.open), "an open session with no turn at work is ready");
	assert(
		used.includes('<span class="live-progress-mark" aria-hidden="true"></span>') && !used.includes("data-progress"),
		"a ready session draws no mark, since nothing is under way or to come",
	);
	assert(!threadFoot(THREAD_STARTING).includes("live-context"), "no context before the agent says");
	const ended = threadFoot(THREAD_CLOSED);
	assert(ended.includes(liveThreadStatusWords.closed), ended);
	assert(
		ended.includes('aria-live="polite" aria-atomic="true"><span class="unseen">') &&
			ended.includes(`<span>${liveThreadStatusWords.closed}</span></span>`),
		"the session's own end is told, after its name",
	);
});

Deno.test("a session whose newest turn waits on this reader opens that turn from its foot", () => {
	// The newest turn was asked by ann and waits on her question.
	const session = JSON.parse(THREAD_OPEN_OPERATES);
	const newest = {
		...session.turns.at(-1),
		asked: { lines: { lines: [{ id: 44, from: "ann", at: 44, author: ANN }] } },
	};
	const state = JSON.stringify({ ...session, turns: [...session.turns.slice(0, -1), newest] });
	const question = wholeSample.entries.findLastIndex((entry) => entry.label === "question");
	assert(question >= 0, "the sample asks a question");
	const waits = standing(
		withEntries(withHead(wholeSample, { room_askers: [ANN] }), wholeSample.entries.slice(0, question + 1)),
		"waiting",
	);
	const under: LiveUnder = {
		draws: () => true,
		useStanding: (opened) =>
			opened.kind === TRANSCRIPT_KIND && opened.number === newest.transcript.reference
				? frameOf(transcript, following(waits, "1", false), settles)
				: null,
		open: noop,
	};
	const at = (reader: string) =>
		threadFoot(state, true, under, {
			poster: "builder",
			room: "#general",
			reader,
			seatAuthor: reader === "ann" ? ANN : undefined,
		});
	const asker = at("ann");
	assert(asker.includes(liveWaitingOnYou), asker);
	const answer = `class="button live-answer" data-variant="link" data-size="normal">${liveAnswerOpen}</button>`;
	assert(asker.includes('<button aria-haspopup="dialog"') && asker.includes(answer), asker);
	assert(asker.indexOf(liveWaitingOnYou) < asker.indexOf(answer), "the act follows the words that say why");
	const other = at("bo");
	assert(other.includes(liveWaitingOnAskers(["ann"])), other);
	assert(!other.includes("live-answer"), "a reader the turn does not wait on has nothing to answer");
	// The turn's own card tells a reader of the wait, so the foot that stands
	// as that turn does keeps its words quiet.
	assert(asker.includes(`aria-live="off" aria-atomic="true"><span>${liveWaitingOnYou}<`), asker);
});

Deno.test("a reader whose share operates changes each setting through its control, and a copy outside a line offers none", () => {
	const operates = settingsOf(THREAD_OPEN_OPERATES, true);
	const model = `aria-haspopup="menu" aria-expanded="false"><span class="unseen">${
		liveSettingNamed("Model")
	}</span>Opus<span class="clamp-chevron" aria-hidden="true"></span></button>`;
	assert(operates.includes(model), operates);
	const toggle = `role="switch" class="live-setting" aria-checked="true" aria-label="Thinking">${
		liveSettingOn("Thinking")
	}</button>`;
	assert(operates.includes(toggle), "a toggle is a switch named by its setting, so its state is heard once");
	for (const state of [THREAD_OPEN_WATCHES, THREAD_CLOSED]) {
		const offered = settingsOf(state, true);
		assert(!offered.includes('aria-haspopup="menu"') && !offered.includes('role="switch"'), offered);
		assert(offered.includes("Opus"), offered);
	}
});

Deno.test("a setting whose change is pending refuses a press and keeps the keyboard on it", () => {
	const settings = parseThread(THREAD_OPEN_OPERATES)?.settings ?? [];
	const press = new ActionRun<[body: string]>(() => () => new Promise(() => {}), noop);
	void press.run(setBody("model", "sonnet"));
	assert(press.busy, "the change is pending");
	const drawn = settings.map((setting) => renderToStaticMarkup(createElement(Setting, { setting, press })));
	assert(drawn.length === 2, "the sample holds a choice and a toggle");
	for (const html of drawn) {
		// A disabled control would drop the focus of the reader who pressed it.
		assert(html.includes('aria-disabled="true"') && !html.includes('disabled=""'), html);
	}
});

Deno.test("a request's prompt reads as the agent wrote it, its code as code", () => {
	const asked = wholeSample.entries.find((entry) =>
		typeof entry.content === "object" && "request" in entry.content.body
	);
	if (asked == null || typeof asked.content !== "object" || !("request" in asked.content.body)) {
		throw new Error("the sample holds a request");
	}
	const request = { ...asked.content.body.request, prompt: "Run `git push`?" };
	const html = opened({ ...linked, entries: [{ ...asked, title: "Push", content: { body: { request } } }] });
	assert(html.includes("<code>git push</code>") && !html.includes("`git push`"), html);
});

Deno.test("a session's title is its bot and room where its line stands", () => {
	const frame = frameOf(thread, {
		phase: "following",
		copy: { revision: "1", state: THREAD_OPEN_OPERATES },
		calls: false,
	}, settles);
	assert(frame.form === "reading", "the thread reads");
	const title = (place: LivePlace | null) =>
		renderToStaticMarkup(createElement(LivePlaceProvider, { value: place }, frame.reading.opened.title));
	assertEquals(title({ poster: "editor", room: "#general", reader: "" }), liveSessionTitle("editor", "#general"));
	assertEquals(title({ poster: "editor", room: null, reader: "" }), "editor");
	assertEquals(title(null), "Claude Code");
});

Deno.test("a command list offers every command at the slash alone and never cuts one, and a row is said as one phrase", () => {
	const commands = parseThread(THREAD_OPEN_OPERATES)?.commands ?? [];
	assert(commands.length > 0, "the sample offers commands");
	const names = commands.map((command) => command.name);
	assertEquals(offered(names, "", true), [...names].sort(), "the slash alone lists every command");
	assertEquals(offered(names, "", false), [], "an empty field that names no command offers nothing");
	const many = Array.from({ length: 12 }, (_, at) => `c${at}`);
	assertEquals(offered(many, "c", true).length, 12, "a command list is never cut");
	assertEquals(offered(many, "c", false).length, 8, "other lists keep a handful");
	const [first] = commands;
	const row = renderToStaticMarkup(
		createElement(SuggestRow, {
			id: "o",
			name: first.name,
			hint: first.description,
			sigil: "/",
			picked: false,
			onPick: noop,
			onTake: noop,
		}),
	);
	assert(row.includes(`<span class="complete-hint">${first.description}</span>`), row);
	assert(row.includes(`aria-label="/${first.name}, ${first.description}"`), "a row is said as one phrase");
});

Deno.test("a command list stands on its first row, and Enter or Tab takes it, as the composer's own list does", () => {
	assertEquals(standingRow(-1, 3, true), 0, "a half-typed command is never what Enter sends");
	assertEquals(standingRow(2, 3, true), 2, "a row walked to stays");
	assertEquals(standingRow(5, 2, true), 1, "a pick past a list that shrank lands on its last row");
	assertEquals(standingRow(-1, 0, true), -1, "an empty list stands on nothing");
	assertEquals(standingRow(-1, 3, false), -1, "a name field picks nothing until the reader walks to it");
	assert(takesRow("Enter", false, true) && takesRow("Enter", false, false), "Enter takes a row in every list");
	assert(takesRow("Tab", false, true), "Tab takes a command");
	assert(!takesRow("Tab", true, true), "Shift+Tab leaves the field");
	assert(!takesRow("Tab", false, false), "Tab leaves a name field");
});

/** A field finishing "al" from two names, driven within one static render:
 * each press is a render-phase update, so the hook draws again after it. The
 * reader focuses the field, walks to the first row, and presses Enter. */
function suggestPresses(held: boolean): { taken: string[]; markup: string } {
	const taken: string[] = [];
	const presses = ["focus", "ArrowDown", "Enter"];
	const key = (name: string) => ({ key: name, shiftKey: false, preventDefault: noop, stopPropagation: noop });
	function Field() {
		const suggest = useSuggest({
			id: "peer",
			label: "Share with",
			offers: ["alice", "albert"],
			value: "al",
			sigil: "@",
			held,
			onTake: (name) => taken.push(name),
		});
		const press = presses.shift();
		if (press === "focus") suggest.caret.onFocus();
		else if (press != null) suggest.keyDown(key(press));
		return createElement("div", null, suggest.list);
	}
	return { taken, markup: renderToStaticMarkup(createElement(Field)) };
}

Deno.test("a field its form holds offers no names and takes none", () => {
	const open = suggestPresses(false);
	assertEquals(open.taken, ["albert"], "an open field takes the row walked to");
	const held = suggestPresses(true);
	assertEquals(held.taken, [], "a held field takes nothing");
	assert(!held.markup.includes('role="listbox"'), "a held field shows no list");
});

Deno.test("a room turn keeps its asker's seat even after its original entry is gone", () => {
	const author = "a".repeat(32);
	const turn = { ...withHead(wholeSample, { room_askers: [author] }), entries: [] };
	const room = { poster: "devbot", room: "#general", reader: "Ann", seatAuthor: author };
	assert(askedTurn(turn, room), "the retained seat owns the turn without the original entry");
	assert(askedTurn(turn, { ...room, reader: "Ada" }), "display spelling grants no authority");
	assert(!askedTurn(turn, { ...room, seatAuthor: "b".repeat(32) }), "a different seat has its own turns");
	assert(!askedTurn(turn, { ...room, seatAuthor: undefined }), "an unknown seat has no turn authority");
	assert(!askedTurn(wholeSample, room), "a turn with no room author has no seat-based controls");
	assert(
		askedTurn(turn, { poster: "devbot", room: null, reader: "ann" }),
		"the direct route carries its own authority",
	);
	assert(!askedTurn(turn, null), "outside a conversation there is no room seat");
});

Deno.test("a session's card is shaped as the conversation pane before its copy arrives, and a record's as text is read", () => {
	assertEquals(openedClass(thread), "live-opened live-opened-conversation");
	assertEquals(openedClass(transcript), "live-opened");
	assertEquals(openedClass(kindOf(TERMINAL_KIND)), "live-opened live-opened-columns");
});

Deno.test("what a person asked opens a record as the line they said: the reader's on the right, anyone else's on the left under their name", () => {
	const ask = linked.entries[0];
	invariant(ask != null && ask.voice === "person", "the sample opens on a person's ask");
	invariant(ask.said != null, "the sample's ask names the line it came from");
	const said = { ...ask.said, author: ANN };
	const authored = withEntries(linked, [{ ...ask, said }, ...linked.entries.slice(1)]);
	const words = `<div class="bubble"><p>Why does the reconnect test fail?</p></div>`;
	const sent = new Date(said.at);
	const time = `<time class="time" dateTime="${sent.toISOString()}">${fmtTime(sent)}</time>`;
	const asked = '<li class="live-entry" data-form="asked"><div class="row ';
	const ownLine = `${asked}mine"><div class="stack"><span class="unseen">You asked</span>`;
	// The reader said it: it stands on the right with no name over it.
	for (
		const place of [
			{ poster: "editor", room: "#general", reader: said.from, seatAuthor: ANN },
			{ poster: "editor", room: null, reader: said.from.toUpperCase() },
		]
	) {
		const own = inPlace(place, authored);
		assert(
			own.includes(`${ownLine}${words}${time}</div></div></li>`),
			own,
		);
	}
	// Another member said it: their avatar, their name and the time under it.
	for (
		const place of [
			{ poster: "editor", room: "#general", reader: "zed" },
			{ poster: "editor", room: null, reader: "zed" },
		]
	) {
		const theirs = inPlace(place, authored);
		assert(
			theirs.includes(`${asked}them"><span class="avatar-chip"`) &&
				theirs.includes(`<div class="who">${said.from}</div>${words}${time}</div></div></li>`),
			theirs,
		);
	}
	// An entry that names no line is never the reader's in a room, and in a
	// direct conversation it is the one member who is not its poster.
	const unnamed = withEntries(
		linked,
		linked.entries.map((entry): TranscriptEntry => ({ ...entry, said: undefined })),
	);
	const bare =
		`${asked}them"><span class="avatar-chip live-avatar-gap" aria-hidden="true"></span><div class="stack">${words}</div></div></li>`;
	assert(
		inPlace({ poster: "editor", room: "#general", reader: "ann" }, unnamed).includes(bare),
		"in a room an entry that names no line is never the reader's",
	);
	assert(
		inPlace({ poster: "editor", room: null, reader: "ann" }, unnamed).includes(
			`${ownLine}${words}</div>`,
		),
		"in a direct conversation the reader is the one who is not the poster",
	);
	assert(
		inPlace({ poster: "editor", room: null, reader: "editor" }, unnamed).includes(bare),
		"a reader who is the poster did not ask",
	);
	const reader = { poster: "editor", room: "#general", reader: "ann", seatAuthor: ANN };
	assertEquals(askedAs(reader, { ...said, from: "ANN", author: "b".repeat(32) }), { mine: false, who: "ANN" });
	assertEquals(askedAs(reader, { ...said, from: "ANN" }), { mine: true, who: null });
	assertEquals(askedAs(null, null), { mine: false, who: null }, "outside any line no ask is the reader's");
	assertEquals(askedAs({ poster: "editor", room: "#general", reader: "ann" }, null), { mine: false, who: null });
	const kept = withEntries(
		linked,
		linked.entries.map((entry): TranscriptEntry => ({ ...entry, content: "withheld" })),
	);
	assert(
		inPlace({ poster: "editor", room: null, reader: "ann" }, kept).includes(
			`${ownLine}<div class="bubble"><p>${linked.entries[0].title}</p>`,
		),
		"a share that keeps the body back still shows the words asked, which are the entry's title",
	);
});

Deno.test("a thread lists a member who asked in two spellings once, as first heard", () => {
	const respelled = THREAD_OPEN_WATCHES.replace('{"id":42,"from":"bo","at":42}', '{"id":42,"from":"ANN","at":42}');
	assertEquals(respelled === THREAD_OPEN_WATCHES, false, "the sample holds the line the test respells");
	assertEquals(parseThread(respelled)?.turns[0]?.askers, ["ann"]);
});

Deno.test('a bare "lines" word is refused, as Rust refuses it', () => {
	const bare = THREAD_OPEN_WATCHES.replace('"asked":"schedule"', '"asked":"lines"');
	assertEquals(bare === THREAD_OPEN_WATCHES, false, "the sample holds the word the test replaces");
	assertEquals(parseThread(bare), null);
});
