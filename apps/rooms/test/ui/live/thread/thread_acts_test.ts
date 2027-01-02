// How an act line draws and how an act posts: stop, an answer and a setting
// post acts on the line's public link for a reader whose copy holds no
// control, and stop and answers only for the turn's askers.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement as h } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../../lib/generated/application_data.ts";
import { THREAD_OPEN_WATCHES } from "../../../../lib/generated/thread_sample.ts";
import { actBody, actText, type LineAct, readPrepare } from "../../../../lib/room/thread_line.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { liveSettingRefused, liveStopName, liveWaitingOnYou } from "../../../../lib/text/live.ts";
import { logActLine } from "../../../../lib/text/log.ts";
import { type SessionActs } from "../../../../web/ui/session/acts.ts";
import type { Conv } from "../../../../web/ui/state/chat/conversation.ts";
import { LiveOpenedView } from "../../../../web/ui/live/LiveOpenedView.tsx";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import { LiveLineView } from "../../../../web/ui/live/LiveLineView.tsx";
import { type LivePlace, LivePlaceProvider, turnLink } from "../../../../web/ui/live/place.ts";
import { following, standing, stopped, withHead } from "../../../../web/ui/live/sample.ts";
import { useStop } from "../../../../web/ui/live/transcript/Stop.tsx";
import { holdsSetting, setBody } from "../../../../web/ui/live/thread/Settings.tsx";
import { answerAct } from "../../../../web/ui/live/transcript/Request.tsx";
import { liveKind } from "../../../../web/ui/live/kinds.ts";
import { postAct } from "../../../../web/ui/session/changes/act.ts";
import type { RoomsSession, Sending } from "../../../../web/ui/session/session.ts";
import type { RoomsStore } from "../../../../web/ui/state/store.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { useAct } from "../../../../web/ui/live/act.ts";
import type { ControlPress } from "../../../../web/ui/live/control.tsx";
import { useLinePlace } from "../../../../web/ui/live/place.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import {
	act,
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
	WORD,
} from "../../../support/thread_page.ts";

function lineKind(word: string) {
	const kind = liveKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}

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

Deno.test("a session preparation act is strict and reads as setup in the session history", () => {
	const body = actBody('{"prepare":true}');
	assert(readPrepare(body), "the exact setup body is recognized");
	assert(!readPrepare(actBody('{"prepare":true,"extra":true}')), "unknown fields do not become setup");
	assert(!readPrepare(actBody('{"prepare":false}')), "false does not request setup");
	const history = [
		...HISTORY,
		line(50, "ann", "", { place: { kind: "in", word: WORD }, act: act("set", '{"prepare":true}') }),
	];
	const html = threadLines("ann", history);
	const words = logActLine("ann", "set", null, true);
	assert(html.includes(`<div class="sys notice"><span class="sys-line">${words}</span></div>`), html);
	assertEquals(words, "ann requested session setup");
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
	const press: RoomsSession["press"] = async (_operation, prepare) => {
		await prepare(fakeHandle<Sending>({
			command: (...asked) => {
				said.push(asked);
				return Promise.reject(new Error("held"));
			},
		}));
		throw new Error("the command settles the press");
	};
	await postAct(fakeHandle<RoomsSession>({ press }), row, thread, act).catch((error) => {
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
	acts: Partial<SessionActs>,
	confirms?: (taken: string) => boolean,
): ControlPress["owner"] | null {
	const held: { press: ControlPress | null } = { press: null };
	function Probe() {
		held.press = useAct(verb, true, undefined, { confirms });
		return null;
	}
	function Placed() {
		const at = useLinePlace("builder", room.key, PUBLIC);
		return h(LivePlaceProvider, { value: place ?? at }, h(Probe));
	}
	onPage(h(Placed), at("bo"), HISTORY, acts);
	// This server-rendered probe has no React re-render between presses.
	return held.press?.owner ?? null;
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

Deno.test("a turn's asker answers its question by an act on its step, and another member only reads it", () => {
	// A member's share shows no control, so the question's step is all a copy
	// names it by.
	const entries = wholeSample.entries.map((entry) =>
		typeof entry.content === "object" && "request" in entry.content.body
			? { ...entry, content: { body: { request: { ...entry.content.body.request, control: null } } } }
			: entry
	);
	const waiting = standing({ ...wholeSample, entries }, "waiting");
	const frame = frameOf(kindOf(TRANSCRIPT_KIND), following(waiting, "1", false), settles);
	if (frame.form !== "reading") throw new Error("the turn reads");
	const body = frame.reading.opened.body;
	const read = (reader: string) => onPage(body, at(reader), HISTORY, { act: () => Promise.resolve() });
	assert(read("ann").includes('data-size="small">Yes</button>'), "ann asked the turn, so they answer its question");
	assert(!read("bo").includes("Yes</button>"), "bo did not ask it, so they read it waiting");
	const retained = frameOf(kindOf(TRANSCRIPT_KIND), stopped(waiting, "unreachable"), settles);
	assert(retained.form === "reading", "the retained record is still readable");
	const place = { ...at("ann"), lineThread: WORD };
	const record = onPage(h(LiveOpenedView, { frame: retained, onRetry: () => {} }), place);
	assert(!record.includes("Yes</button>"), "a retained question offers no answer even while room posting works");
	assert(!record.includes(liveStopName(waiting.head.title)), "a retained turn offers no stop");
	assert(!record.includes(liveWaitingOnYou), "the retained wait does not call on this reader to answer");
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
	}, () => acts.length > 0);
	assert(press != null, "a member may change a setting");
	await press.run('{"id":"model","value":"sonnet"}');
	assertEquals(acts, [[room.key, act("set", '{"id":"model","value":"sonnet"}'), WORD]]);
});

Deno.test("a setting press keeps one posted act and settles on the observed value", async () => {
	let current = "small";
	const { promise: posted, resolve: acknowledge } = Promise.withResolvers<void>();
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

Deno.test("an act refused after its view closed is said in a notice, unless the copy already shows it", async () => {
	for (const shown of [false, true]) {
		const posting = Promise.withResolvers<void>();
		const held: { press: ControlPress | null; page: RoomsStore | null } = { press: null, page: null };
		let shows = false;
		let late = 0;
		const Probe = () => {
			held.press = useAct("set", true, undefined, { confirms: () => shows, onLate: () => late++ });
			return null;
		};
		onPage(h(Probe), at("ann"), HISTORY, { act: () => posting.promise }, true, (page) => {
			held.page = page;
		});
		const { press, page } = held;
		assert(press != null && page != null, "the reader can change a setting");
		const changing = press.run(setBody("model", "sonnet"));
		shows = shown;
		press.cancel();
		const why = new Error("the bot went away");
		posting.reject(why);
		await changing;
		assertEquals(
			page.get().toasts.map((notice) => notice.text),
			shown ? [] : [liveSettingRefused(refusalText(why))],
		);
		assertEquals(late, shown ? 0 : 1, "its owner hears the refusal as well");
	}
});

Deno.test("an act whose result expired was posted, and one that was refused says so", async () => {
	const { ResultExpired } = await import("../../../../web/ui/session/changes/operation.ts");
	const row = fakeHandle<Conv>({ type: "dm", persistId: "direct" });
	const ending = (error: Error) =>
		postAct(fakeHandle<RoomsSession>({ press: () => Promise.reject(error) }), row, null, act("stop", ""));
	await ending(new ResultExpired());
	const refused = await ending(new Error("refused")).then(() => null, (error) => error);
	assertEquals(refused instanceof Error && refused.message, "refused");
});
