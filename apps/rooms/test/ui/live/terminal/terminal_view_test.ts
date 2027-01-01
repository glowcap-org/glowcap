// A command a line points at, drawn from the states the terminal kind itself
// generated, through the production drawing the page's Rust module answers.
// The kind's screen decides what the output looks like, so these hold what
// the page makes of a drawing: the card's one line, its stop, and the opened
// view's rows, notes, and colors.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement } from "react";
import { pageMarkup } from "../../../support/page_markup.ts";
import * as z from "zod/mini";
import {
	TERMINAL_KIND,
	TERMINAL_LINES_WORD,
	TERMINAL_MAX_COLUMNS,
	TERMINAL_MAX_HISTORY_ROWS,
	TERMINAL_MAX_ROWS,
} from "../../../../lib/generated/application_data.ts";
import {
	TERMINAL_CLEARED_WHOLE,
	TERMINAL_EXITED_BRIEF,
	TERMINAL_FAILED_BRIEF,
	TERMINAL_FAILED_WHOLE,
	TERMINAL_LOST_BRIEF,
	TERMINAL_OUTLINE_WHOLE,
	TERMINAL_RUNNING_BRIEF,
	TERMINAL_RUNNING_WHOLE,
	TERMINAL_SILENT_EXITED_WHOLE,
	TERMINAL_SILENT_WHOLE,
	TERMINAL_STOPPED_BRIEF,
} from "../../../../lib/generated/terminal_sample.ts";
import { liveExited, liveProgressWords, liveRunning } from "../../../../lib/text/live.ts";
import {
	liveOutputCleared,
	liveOutputGone,
	liveOutputNone,
	liveOutputNotYet,
	liveOutputWithheld,
	liveTerminalOutput,
	liveTypeName,
} from "../../../../lib/text/live_opened.ts";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind } from "../../../../web/ui/live/kind.ts";
import { openedKind } from "../../../../web/ui/live/opened_kinds.ts";
import { DrawingSchema, readTerminal } from "../../../../web/ui/live/terminal/drawing.ts";
import { terminalRows } from "../../../../web/ui/live/terminal/TerminalOpened.tsx";
import { LiveLineView } from "../../../../web/ui/live/LiveLineView.tsx";
import { LiveOpenedView } from "../../../../web/ui/live/LiveOpenedView.tsx";
import type { Followed } from "../../../../web/ui/session/following.ts";
import { initializeApplication } from "../../../support/application.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

await initializeApplication();

function ok(condition: unknown, message = "the expected condition did not hold"): asserts condition {
	assert(condition, message);
}

const registered = openedKind(TERMINAL_KIND);
if (registered == null) throw new Error("the terminal kind is registered");
const kind: LiveKind = registered;
const noop = () => {};
const settles: LiveCall = () => Promise.resolve("");

function following(state: string, calls = true): Followed {
	return { phase: "following", copy: { revision: "1", state }, calls };
}

function line(state: string, calls = true): string {
	const frame = frameOf(kind, following(state, calls), settles);
	return pageMarkup(
		createElement(LiveLineView, { frame, words: "words", hasText: false, onOpen: noop, onRetry: noop }),
	);
}

function opened(state: string, calls = true): string {
	const frame = frameOf(kind, following(state, calls), settles);
	return pageMarkup(createElement(LiveOpenedView, { frame, onRetry: noop }));
}

function count(html: string, part: string): number {
	return html.split(part).length - 1;
}

Deno.test("a command's line names it and how it stands, and only a running one it can stop holds Stop", () => {
	for (
		const [state, word, mark] of [
			[TERMINAL_RUNNING_BRIEF, liveRunning, "working"],
			[TERMINAL_EXITED_BRIEF, liveProgressWords.done, "done"],
			[TERMINAL_FAILED_BRIEF, liveExited(101), "failed"],
			[TERMINAL_STOPPED_BRIEF, liveProgressWords.stopped, "stopped"],
			[TERMINAL_LOST_BRIEF, liveProgressWords.lost, "lost"],
		]
	) {
		const html = line(state);
		ok(html.includes('<span class="live-command">tests</span>'), html);
		ok(
			html.includes(
				`aria-live="polite" aria-atomic="true"><span class="unseen">tests</span><span id="words">${word}<`,
			),
			html,
		);
		ok(html.includes(`data-progress="${mark}"`), html);
		assertEquals(
			count(html, 'class="live-progress-mark live-stop"'),
			state === TERMINAL_RUNNING_BRIEF ? 1 : 0,
			word,
		);
	}
	// A view that calls no control draws none.
	assertEquals(count(line(TERMINAL_RUNNING_BRIEF, false), "live-stop"), 0);
});

Deno.test("an opened command shows its rows as its terminal draws them", () => {
	const html = opened(TERMINAL_RUNNING_WHOLE);
	// The record's one region scrolls both ways, so a row wider than the card
	// scrolls without a pointer.
	ok(
		html.includes(
			`tabindex="0" role="region" aria-label="${liveTerminalOutput}"><div class="record-body"><pre class="live-terminal"`,
		),
		html,
	);
	ok(html.includes("test result: "), html);
	// The command stands under its name, apart from what it printed.
	ok(html.includes('<div class="live-detail"><span class="clamp">cargo test --workspace</span></div>'), html);
	ok(
		html.includes('data-typing=""><span class="live-terminal-row">   Compiling rooms'),
		html,
	);
	// Every row the screen drew, blank ones between included, and none past
	// the last one that shows.
	assertEquals(count(html, 'class="live-terminal-row"'), 10);
	ok(html.includes('<span style="color:var(--terminal-2)">ok</span>'), html);
	ok(html.includes('<span style="color:var(--terminal-1)" data-marks="bold">FAILED</span>'), html);
	ok(html.includes('data-marks="dim">0.41s</span>'), html);
	ok(!html.includes("\x1b"), "no escape sequence reaches the page");
	ok(!html.includes(liveOutputGone), html);
});

Deno.test("a row keeps its key when the oldest rows are trimmed, so a repaint adds only the new row", () => {
	const row = (text: string) => ({ runs: [{ text, ink: null, paper: null, marks: [] }], rest: null });
	const keys = (texts: readonly string[], gone: number) =>
		terminalRows(texts.map(row), gone).map((element) => element.key);
	assertEquals(keys(["a", "b", "c"], 0), ["0", "1", "2"]);
	// "a" is trimmed and "d" printed: "b" and "c" keep their keys.
	assertEquals(keys(["b", "c", "d"], 1), ["1", "2", "3"]);
});

Deno.test("a dim run mixes toward the ground it is drawn on, its own or its row's", () => {
	const run = (ink: "ink" | "paper" | null, paper: "ink" | "paper" | null) => ({
		text: "x",
		ink,
		paper,
		marks: ["dim" as const],
	});
	const html = (runs: ReturnType<typeof run>[], rest: "ink" | null) =>
		pageMarkup(createElement("pre", null, terminalRows([{ runs, rest }], 0)));
	// An inverse run's ink is the terminal's paper, drawn on the terminal's ink.
	const inverse = html([run("paper", "ink")], null);
	ok(inverse.includes("--run-ink:var(--paper);background:var(--ink);--run-paper:var(--ink)"), inverse);
	const onRow = html([run(null, null)], "ink");
	ok(onRow.includes('style="background:var(--ink);--run-paper:var(--ink)"'), onRow);
});

Deno.test("an opened command that printed nothing says whether it may yet", () => {
	const running = opened(TERMINAL_SILENT_WHOLE);
	ok(running.includes(liveOutputNotYet), running);
	ok(!running.includes(liveOutputNone), running);
	const ended = opened(TERMINAL_SILENT_EXITED_WHOLE);
	ok(ended.includes(liveOutputNone), ended);
	ok(!ended.includes(liveOutputNotYet), ended);
});

Deno.test("a reader who may stop a running command types into it, from before it prints anything", () => {
	const typing = `<textarea class="live-type" aria-label="${liveTypeName("")}`;
	for (const state of [TERMINAL_RUNNING_WHOLE, TERMINAL_SILENT_WHOLE]) {
		const html = opened(state);
		assertEquals(count(html, typing), 1, state);
	}
	for (const html of [opened(TERMINAL_RUNNING_WHOLE, false), opened(TERMINAL_SILENT_EXITED_WHOLE)]) {
		ok(!html.includes("<textarea"), "a view that calls nothing, or an ended command, takes no typing");
	}
	ok(!opened(TERMINAL_SILENT_EXITED_WHOLE).includes("<pre"), "an ended command that printed nothing draws no rows");
});

Deno.test("an opened command says when its earliest output is gone, its screen is clear, or none is shared", () => {
	const ended = opened(TERMINAL_FAILED_WHOLE);
	ok(ended.includes(liveOutputGone), ended);
	ok(!ended.includes("Compiling rooms"), ended);
	ok(ended.includes(liveExited(101)), ended);
	const cleared = opened(TERMINAL_CLEARED_WHOLE);
	ok(cleared.includes(liveOutputCleared), cleared);
	ok(!cleared.includes(liveOutputNotYet), cleared);
	const outline = opened(TERMINAL_OUTLINE_WHOLE);
	ok(outline.includes(liveOutputWithheld), outline);
	ok(!outline.includes("live-terminal"), outline);
});

Deno.test("a state the terminal kind does not hold reads as nothing", () => {
	for (const state of ["{", "{}", JSON.stringify({ title: "x" })]) {
		assertEquals(kind.read(state, null, null), null, state);
	}
});

Deno.test("a drawing holds the lines, runs and text the Rust drawing can emit and no more", () => {
	const drawn = readTerminal(TERMINAL_RUNNING_WHOLE);
	ok(drawn != null && typeof drawn.output === "object", "the sample draws rows");
	const blank = { runs: [], rest: null };
	const withLines = (lines: unknown[]) => ({
		...drawn,
		output: { [TERMINAL_LINES_WORD]: { gone: 0, printed: true, lines } },
	});
	const accepted = (value: unknown) => z.safeParse(DrawingSchema, value).success;
	const most = TERMINAL_MAX_HISTORY_ROWS + TERMINAL_MAX_ROWS;
	ok(accepted(withLines(Array(most).fill(blank))), "the most lines Rust draws are read");
	ok(!accepted(withLines(Array(most + 1).fill(blank))), "one line more is refused");
	const run = (text: string) => ({ text, ink: null, paper: null, marks: [] });
	ok(accepted(withLines([{ runs: [run("x".repeat(2 * TERMINAL_MAX_COLUMNS))], rest: null }])));
	ok(!accepted(withLines([{ runs: [run("x".repeat(2 * TERMINAL_MAX_COLUMNS + 1))], rest: null }])));
	ok(accepted(withLines([{ runs: Array(TERMINAL_MAX_COLUMNS).fill(run("x")), rest: null }])));
	ok(!accepted(withLines([{ runs: Array(TERMINAL_MAX_COLUMNS + 1).fill(run("x")), rest: null }])));
});
