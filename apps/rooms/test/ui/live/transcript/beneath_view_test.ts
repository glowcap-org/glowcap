// What a record opened beneath itself, drawn in the opened view: the step
// that links it and the foot's list of what still runs. The objects stand as
// fixed frames, so these hold what the record makes of how each one stands.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement, isValidElement, type ReactNode } from "react";
import { pageMarkup } from "../../../support/page_markup.ts";
import { TERMINAL_KIND, TRANSCRIPT_KIND } from "../../../../lib/generated/application_data.ts";
import { TERMINAL_EXITED_BRIEF, TERMINAL_RUNNING_BRIEF } from "../../../../lib/generated/terminal_sample.ts";
import { BRIEF_OUTLINE_SAMPLE } from "../../../../lib/generated/transcript_sample.ts";
import { liveProgressWords, liveStatusWords } from "../../../../lib/text/live.ts";
import { liveChildNamed, liveStillRunning } from "../../../../lib/text/live_opened.ts";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind, LiveUnder } from "../../../../web/ui/live/kind.ts";
import { openedKind } from "../../../../web/ui/live/opened_kinds.ts";
import { LiveOpenedView } from "../../../../web/ui/live/LiveOpenedView.tsx";
import { following, wholeSample } from "../../../../web/ui/live/sample.ts";
import { Beneath } from "../../../../web/ui/live/LiveOpened.tsx";
import { openedBy, OpensStep } from "../../../../web/ui/live/transcript/Beneath.tsx";
import { TranscriptWhere } from "../../../../web/ui/live/transcript/Within.tsx";
import type { Followed, Opened } from "../../../../web/ui/session/following.ts";
import { initializeApplication } from "../../../support/application.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

await initializeApplication();

function kindOf(word: string): LiveKind {
	const kind = openedKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}
const transcript = kindOf(TRANSCRIPT_KIND);
const terminal = kindOf(TERMINAL_KIND);
const settles: LiveCall = () => Promise.resolve("");
const noop = () => {};

function command(state: string): Followed {
	return { phase: "following", copy: { revision: "1", state }, calls: false };
}

/** A view that reaches each object beneath it as `state`, or that draws no
 * such kind, and records what it was asked to open. */
function beneath(state: string | null, opens: Opened[] = [], kind = terminal): LiveUnder {
	return {
		draws: () => true,
		drawStanding: (_, draw) => draw(state == null ? null : frameOf(kind, command(state), settles)),
		open: (opened) => opens.push(opened),
	};
}

function opened(under: LiveUnder | null): string {
	const frame = frameOf(transcript, following(wholeSample, "1", false), settles, under);
	return pageMarkup(createElement(LiveOpenedView, { frame, onRetry: noop }));
}

function count(html: string, part: string): number {
	return html.split(part).length - 1;
}

const linking = wholeSample.entries.filter((entry) => openedBy(entry) != null);
const running = terminal.read(TERMINAL_RUNNING_BRIEF, null, null);
if (running == null) throw new Error("the running sample reads");

Deno.test("a linked kind the reader cannot open leaves the producer's name visible", () => {
	const value = { ...wholeSample, head: { ...wholeSample.head, within: { kind: "unregistered", reference: 1 } } };
	const under = { ...beneath(null), draws: () => false };
	const html = pageMarkup(createElement(TranscriptWhere, { value, under, call: null }));
	assert(html.includes(value.head.producer), html);
});

Deno.test("a step that links an object opens it and is marked by how the object stands", () => {
	assertEquals(linking.length, 1, "the sample links one object");
	const html = opened(beneath(TERMINAL_RUNNING_BRIEF));
	assertEquals(count(html, 'data-form="opens"'), 1);
	assertEquals(count(html, 'aria-haspopup="dialog"'), 2, "the step and the foot each open it");
	assert(html.includes(`aria-label="${running.stands}"`), "the mark says how it stands in its own card's words");
	assert(html.includes(`>${running.title}</span>`), "the step is named as the object names itself");
	assert(!html.includes(liveChildNamed(TERMINAL_KIND)), "no step says only that something is linked");
	const ended = opened(beneath(TERMINAL_EXITED_BRIEF));
	assert(ended.includes(`aria-label="${liveProgressWords.done}"`), ended);
	const unread = opened(beneath("not a terminal"));
	assert(unread.includes(`aria-label="${liveStatusWords.pending}"`), "an object not yet read is not marked done");
});

Deno.test("the foot lists what still runs beneath the record, and nothing once it ends", () => {
	const html = opened(beneath(TERMINAL_RUNNING_BRIEF));
	const foot = html.slice(html.indexOf('class="live-status-bar"'));
	assert(foot.includes(`>${liveStillRunning}</h3><ul class="live-under-list"><li class="live-under-row"`), foot);
	assertEquals(count(foot, 'class="live-under-row"'), 1);
	const ended = opened(beneath(TERMINAL_EXITED_BRIEF));
	assert(!ended.includes('class="live-under-row"'), "a command that ended leaves the list, which is then hidden");
});

Deno.test("a step whose object this page cannot draw, or a view that opens nothing, opens nothing", () => {
	for (const html of [opened(beneath(null)), opened(null)]) {
		assertEquals(count(html, 'aria-haspopup="dialog"'), 0);
		assert(!html.includes('class="live-under-row"'), "the foot lists nothing it cannot open");
	}
	const undrawn = opened(beneath(null));
	const [entry] = linking;
	assert(entry != null && undrawn.includes(`aria-label="${liveStatusWords[entry.status]}"`), undrawn);
	assert(opened(null).includes(liveChildNamed(TERMINAL_KIND)), "a view that opens nothing says what is linked");
});

Deno.test("a subagent's transcript is named, marked, and listed by how it stands, as a command is", () => {
	const subagent = transcript.read(BRIEF_OUTLINE_SAMPLE, null, null);
	assert(subagent != null && subagent.progress === "waiting", "the brief sample waits on someone");
	const html = opened(beneath(BRIEF_OUTLINE_SAMPLE, [], transcript));
	assert(html.includes(`>${subagent.title}</span>`), "the step is named as the subagent's transcript names itself");
	assert(html.includes(`aria-label="${subagent.stands}"`), "the mark says how it stands in its own card's words");
	const foot = html.slice(html.indexOf('class="live-status-bar"'));
	assertEquals(count(foot, 'class="live-under-row"'), 1, "one waiting on someone is listed");
	assert(subagent.now != null, "the sample is on a step");
	// The sample's step is a command whose body the brief copy withholds, so
	// it keeps a command's face.
	const step = /<span class="live-step live-entry-now" data-code="" id="([^"]+)"><span class="live-label">/g;
	const named = [...html.matchAll(step)];
	assertEquals(named.length, 1, "the foot names the step it is on, and the record's step keeps one line");
	const [now] = named;
	assert(now.index != null, "a match says where it is");
	assert(
		html.slice(now.index).startsWith(
			`${now[0]}${subagent.now.label}</span><span class="live-step-title">${subagent.now.title}</span>`,
		),
		foot,
	);
	assert(foot.includes(`aria-describedby="${now[1]}"`), "the step describes the row's button, not its name");
	assert(!opened(beneath(TERMINAL_RUNNING_BRIEF)).includes("live-entry-now"), "a command names no step");
});

/** Press the row under `node` that opens something, as the element it was
 * pressed on would. False when no row there opens anything. */
function press(node: ReactNode): boolean {
	if (!isValidElement<{ opens?: unknown; children?: ReactNode }>(node)) return false;
	const { opens } = node.props;
	if (typeof opens !== "function") return press(node.props.children);
	Reflect.apply(opens, undefined, [{}]);
	return true;
}

Deno.test("pressing the step opens the object it links, by its number and kind", () => {
	const opens: Opened[] = [];
	const [entry] = linking;
	assert(entry != null, "the sample links an object");
	const at = openedBy(entry);
	assert(at != null, "the step names the object");
	const step = OpensStep({ entry, opened: at, under: beneath(TERMINAL_RUNNING_BRIEF, opens) });
	assert(press(step), "the step can be pressed");
	assertEquals(opens, [{ number: 3, kind: TERMINAL_KIND }]);
});

Deno.test("another object opened beneath a record never draws the last one while it waits", () => {
	const whole = { kind: TRANSCRIPT_KIND, link: "parent", depth: "whole" as const, under: [] };
	const keyOf = (number: number) => {
		const opened = { number, kind: TERMINAL_KIND };
		return Beneath({ whole, view: { opened }, open: true, onClose: noop }).key;
	};
	assertEquals(keyOf(1), keyOf(1));
	assert(keyOf(1) !== keyOf(2), "each object keeps its own drawing");
});
