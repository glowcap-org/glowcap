// A followed object inside a line and in the opened view. The page's store
// answers what is followed and the kind answers how it is drawn, so these draw
// from fixed values with no session: each frame the store can be in, each
// form a transcript body takes, and the rules that keep a line quiet and its
// height steady.
/// <reference lib="dom" />
import "../support/match_media.ts";
import { createElement, isValidElement, type ReactElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import {
	ENDING_WORDS,
	TERMINAL_KIND,
	TRANSCRIPT_KIND,
	TRANSCRIPT_MAX_TITLE_BYTES,
	TRANSCRIPT_STOP_VERB,
} from "../../lib/application_data.ts";
import type { LineLink } from "../../lib/archive/record.ts";
import { managedSessionText } from "../../lib/text/managed_session.ts";
import {
	liveOpenName,
	livePaused,
	liveProgressWords,
	liveRefused,
	liveRetry,
	liveStatusWords,
	liveStopName,
	liveUndialed,
	liveUnreachable,
	liveUnread,
} from "../../lib/text/live.ts";
import { liveLoading } from "../../lib/text/live_parts.ts";
import {
	liveAskNotKept,
	liveAskWaiting,
	liveChildNamed,
	liveGone,
	liveJumpToLatest,
	liveLatest,
	liveStepsLabel,
	liveTrimmed,
} from "../../lib/text/live_opened.ts";
import type { Transcript, TranscriptEntry } from "../../lib/live/transcript.ts";
import type { LiveCall } from "../../web/ui/live/kind.ts";
import type { ControlPress } from "../../web/ui/live/control.tsx";
import { ProgressMark } from "../../web/ui/live/Marks.tsx";
import { useStop } from "../../web/ui/live/transcript/Stop.tsx";
import { kept } from "../../web/ui/live/kept.ts";
import { liveKind } from "../../web/ui/live/kinds.ts";
import { LiveLineView } from "../../web/ui/live/LiveLineView.tsx";
import { openedHead } from "../../web/ui/live/LiveOpenedView.tsx";
import { titleCut } from "../../web/ui/live/transcript/AskRest.tsx";
import { ModalHead } from "../../web/ui/ModalHead.tsx";
import { LiveLineViews } from "../../web/ui/live/LiveLine.tsx";
import { LiveLines } from "../../web/ui/live/LiveLines.tsx";
import { watchNear } from "../../web/ui/live/near_screen.ts";
import {
	briefSample,
	following,
	standing,
	stopped,
	wholeSample,
	withHead,
	withProse,
} from "../../web/ui/live/sample.ts";
import { standing as standsAt } from "../../web/ui/live/stick_to_end.ts";
import type { Followed } from "../../web/ui/session/managed/following.ts";
import { assertEquals } from "../assert.ts";
import { count, frame, noop, ok, opened, withEntries } from "../support/live_view.ts";
import { initializeApplication } from "../support/application.ts";

await initializeApplication();

/** The id a line gives its card's words. */
const WORDS = "words";

function line(followed: Followed | null, onRetry = noop, hasText = true): string {
	return renderToStaticMarkup(
		createElement(LiveLineView, { frame: frame(followed), words: WORDS, hasText, onOpen: noop, onRetry }),
	)
		.replaceAll("&#x27;", "'");
}

/** A card's live words as a reader is told of them: whole, after the work's
 * name, while the opener is described by the words alone. */
function told(title: string, words: string): string {
	return `class="live-progress" aria-live="polite" aria-atomic="true"><span class="unseen">${title}</span>` +
		`<span id="${WORDS}">${words}</span></span>`;
}

/** Components that hold state, so their output cannot be read by calling them. */
const HOLDS_STATE: ReadonlySet<string> = new Set(["Button", "TranscriptLine"]);

/** The first element under `node` that `match` accepts, looking through the output of a component that holds no state. */
function find(
	node: unknown,
	match: (element: ReactElement<Record<string, unknown>>) => boolean,
): ReactElement<Record<string, unknown>> | null {
	if (Array.isArray(node)) {
		for (const child of node) {
			const found = find(child, match);
			if (found != null) return found;
		}
		return null;
	}
	if (!isValidElement<Record<string, unknown>>(node)) return null;
	if (match(node)) return node;
	if (typeof node.type === "function" && !HOLDS_STATE.has(node.type.name)) {
		return find(Reflect.apply(node.type, undefined, [node.props]), match);
	}
	return find(node.props.children, match);
}

Deno.test("a kind this page does not draw draws nothing and follows nothing", () => {
	assertEquals(liveKind("spreadsheet"), null);
	// Rendering a followed line outside the page's session would refuse, so an
	// empty answer here also says no view was made to follow anything.
	assertEquals(
		renderToStaticMarkup(
			createElement(LiveLineViews, {
				links: [["spreadsheet", "ocapn://x"], ["nope", "y"]],
				hasText: false,
				convKey: "room",
				from: "helper",
			}),
		),
		"",
	);
});

Deno.test("a line holds a place for each card it will draw while the code that draws them loads", () => {
	const lines = (links: readonly LineLink[], hasText: boolean) =>
		renderToStaticMarkup(createElement(LiveLines, { links, hasText, convKey: "room", from: "helper" }));
	// The place is the card a line's object waits in, in the box and the line
	// the loaded views stand in, so their arrival moves nothing.
	const place = `<div class="live-line">${line(null)}</div>`;
	assertEquals(
		lines([[TRANSCRIPT_KIND, "a"], ["spreadsheet", "b"], [TERMINAL_KIND, "c"]], true),
		`<div class="live-lines">${place}${place}</div>`,
	);
	assertEquals(lines([[TRANSCRIPT_KIND, "a"]], false), `<div class="live-lines" data-wordless="">${place}</div>`);
	// A line that links nothing this page draws holds no place.
	assertEquals(lines([["spreadsheet", "b"]], true), "");
});

Deno.test("a line has a held place until the first answer", () => {
	for (const followed of [null, { phase: "asking" } as const]) {
		const html = line(followed);
		ok(html.includes('data-form="waiting"'), html);
		ok(!html.includes("<button"), "a place with nothing to open is not a button");
	}
});

Deno.test("a followed transcript is one button named by its title and what it opens, and described by how it stands", () => {
	const html = line(following(briefSample, "1", false));
	assertEquals(count(html, "<button"), 1);
	// The words describe the opener as the reader sees them, which for a
	// waiting turn may be that it waits for them.
	const opener = `aria-label="${liveOpenName(briefSample.head.title)}" aria-describedby="${WORDS}"`;
	ok(html.includes(opener), html);
	ok(html.includes(`<span id="${WORDS}">${liveProgressWords.waiting}<`), html);
	ok(html.includes('class="live-open"'), html);
	ok(!html.includes("live-retry"), "a live copy offers no retry");
});

Deno.test("the owner's mark is the stop, and every other reader's mark is only a mark", () => {
	const working = following(briefSample);
	const stop = 'aria-label="Stop: fix the flaky test"';
	assertEquals(count(line(working), stop), 1);
	assertEquals(count(opened(working), stop), 1);
	const act = (html: string) => {
		const at = html.lastIndexOf("<button", html.indexOf(stop));
		return html.slice(at, html.indexOf(">", at));
	};
	for (const html of [line(working), opened(working)]) {
		const drawn = act(html);
		ok(drawn.includes('class="live-progress-mark live-stop"'), "a line and the opened view press the mark");
		ok(html.includes('class="live-stop-glyph"'), "and it carries the stopped square in both");
		assertEquals(count(html, "live-progress-mark"), 1, "the row is still one mark");
		ok(!html.includes(">Stop<"), "no stop is a word");
	}
	const watching = following(briefSample, "1", false);
	for (const html of [line(watching), opened(watching)]) {
		ok(!html.includes(stop) && !html.includes("live-stop"), "a hold that only reads draws no control");
		ok(after(html, 'class="live-work"').includes('<span class="live-progress-mark"'), "only the mark");
	}
	const without = following(withHead(briefSample, { stop: null }));
	ok(!line(without).includes(stop) && !opened(without).includes(stop), "a copy that holds no control draws none");
	ok(!opened(stopped(briefSample, "unreachable")).includes(stop), "a follow that stopped calls nothing");
});

Deno.test("pressing the owner's mark calls the stop control by its number with the kind's verb", async () => {
	const called: [number, string, string][] = [];
	const call: LiveCall = (...asked) => {
		called.push(asked);
		return Promise.resolve("");
	};
	const held: { press: ControlPress | null } = { press: null };
	const probe = (transcript: Transcript) => () => {
		held.press = useStop(transcript, call);
		return null;
	};
	renderToStaticMarkup(createElement(probe(withHead(briefSample, { stop: null }))));
	assertEquals(held.press, null, "a copy that holds no control has nothing to press");
	renderToStaticMarkup(createElement(probe(briefSample)));
	ok(held.press != null, "the copy holds the control");
	const press = held.press;
	const drawn: { mark: unknown } = { mark: null };
	renderToStaticMarkup(createElement(() => {
		drawn.mark = ProgressMark({ word: "working", stop: press, title: briefSample.head.title });
		return null;
	}));
	ok(isValidElement<{ onClick: () => void }>(drawn.mark), "the mark is drawn");
	drawn.mark.props.onClick();
	await Promise.resolve();
	assertEquals(called, [[briefSample.head.stop?.reference, TRANSCRIPT_STOP_VERB, ""]]);
	assertEquals(held.press.why, "");
});

Deno.test("a closed object still draws, and a gone one draws nothing beside the line's own words", () => {
	const ended = standing(briefSample, { closed: "done" });
	ok(line(stopped(ended, "closed")).includes(liveProgressWords.done));
	assertEquals(line(stopped(ended, "gone")), "");
	assertEquals(line(stopped(null, "gone")), "");
	ok(opened(stopped(null, "gone")).includes(liveGone));
	assertEquals(openedHead(frame(stopped(null, "gone"))).title, "Live record unavailable");
});

Deno.test("a gone object in a line with no words of its own says it is gone in the card's place", () => {
	const html = line(stopped(null, "gone"), noop, false);
	ok(html.includes(`<div class="live-card" data-form="note"><div class="live-note"><span>${liveGone}</span>`), html);
});

Deno.test("a stop the session may undo keeps the dimmed copy and offers to ask again", () => {
	for (
		const [word, said] of [["unreachable", liveUnreachable], ["paused", livePaused], [
			"refused",
			liveRefused,
		]] as const
	) {
		const html = line(stopped(briefSample, word));
		ok(html.includes('data-dim=""'), word);
		ok(html.includes(said), html);
		assertEquals(count(html, "<button"), 2);
		ok(html.includes(liveRetry), html);
	}
	const bare = line(stopped(null, "unreachable"));
	ok(bare.includes(liveUnreachable) && bare.includes(liveRetry), bare);
	ok(!bare.includes("live-open"), "words alone are not something to open");
});

Deno.test("the opened view tells a reader of its note, and a card keeps its note quiet", () => {
	const view = opened(stopped(briefSample, "unreachable")).replaceAll("&#x27;", "'");
	ok(view.includes(`<div class="live-note" role="status"><span>${liveUnreachable}</span>`), view);
	// One host going away stops every card that follows it, so a card telling
	// of it would say it once per card.
	for (const html of [line(stopped(briefSample, "unreachable")), line(stopped(null, "unreachable"))]) {
		ok(html.includes('<div class="live-note"><span>'), html);
	}
});

Deno.test("each stop says its own cause, and asking again is offered only where it may help", () => {
	const said = [liveUnreachable, liveRefused, liveUndialed, liveUnread, livePaused];
	assertEquals(new Set(said).size, said.length, "no two causes share their words");
	for (const [word, own] of [["undialed", liveUndialed], ["retired", liveUnread]] as const) {
		for (const html of [line(stopped(briefSample, word)), line(stopped(null, word))]) {
			ok(html.includes(own), html);
			ok(!html.includes(liveRetry) && !html.includes(liveUnreachable), html);
		}
	}
	ok(line(stopped(null, "refused")).includes(liveRefused));
});

Deno.test("a host that is not asked yet holds the card's place, and never reads as out of reach", () => {
	assertEquals(line(stopped(null, "opening")), line({ phase: "asking" }));
	assertEquals(line(stopped(briefSample, "opening")), line(following(briefSample, "1", false)));
	ok(!opened(stopped(briefSample, "opening")).includes(liveUnreachable));
});

Deno.test("a refusal says why and offers to ask again, and an unreadable copy offers nothing", () => {
	const refused = line({ phase: "refused", reason: "The session said no." });
	ok(refused.includes("The session said no.") && refused.includes(liveRetry), refused);
	const unreadable = line({ phase: "following", copy: { revision: "1", state: "not json" }, calls: false });
	ok(unreadable.includes(managedSessionText.followUnreadable), unreadable);
	ok(!unreadable.includes("<button"), unreadable);
});

Deno.test("retry reaches the function the line was given", () => {
	let asked = 0;
	const tree = LiveLineView({
		frame: frame(stopped(briefSample, "unreachable")),
		words: WORDS,
		hasText: true,
		onOpen: noop,
		onRetry: () => asked++,
	});
	const retry = find(tree, (element) => String(element.props.className) === "live-retry");
	ok(retry != null && typeof retry.props.onClick === "function", "the retry is a button with a handler");
	(retry.props.onClick as () => void)();
	assertEquals(asked, 1);
	const open = find(tree, (element) => String(element.props.className) === "live-open");
	ok(open != null, "the card opens");
});

Deno.test("a working line is one line that names its newest step in the title's place", () => {
	const newest = briefSample.entries[briefSample.entries.length - 1];
	const html = line(following(briefSample));
	ok(html.includes(`<span class="live-step-title">${newest.title}</span>`), html);
	ok(html.includes(`<span class="live-label">${newest.label}</span>`), html);
	ok(!html.includes("live-title") && !html.includes(briefSample.head.producer), html);
	assertEquals(count(html, "live-step-title"), 1);
	// Words the work said are drawn above the card, so they are no step to name.
	const speaking = withEntries(briefSample, withProse(briefSample, "Looking.").entries.slice(0, 1));
	const said = line(following(speaking));
	ok(said.includes(`<strong class="live-title">${briefSample.head.title}</strong>`), said);
	ok(!said.includes("live-step"), said);
	// Before its first step a line names the work.
	ok(line(following(withEntries(briefSample, []))).includes("live-title"));
});

Deno.test("only the progress words are live, and each status says itself by name", () => {
	const html = line(following(briefSample));
	// The log tells of each line that lands, so a card that changes step by
	// step is quiet but for the words that say how its work stands.
	for (const card of [html, line(null)]) {
		ok(card.startsWith('<div class="live-card"') && card.includes('aria-live="off"'), card);
	}
	assertEquals(count(html, 'aria-live="polite"'), 1);
	ok(html.includes(told(briefSample.head.title, liveProgressWords.waiting)), html);
	const named = line(following(withEntries(briefSample, [])));
	ok(named.includes(told(briefSample.head.title, liveProgressWords.waiting)), named);
	const record = opened(following(wholeSample));
	for (const { status } of wholeSample.entries) {
		ok(record.includes(`aria-label="${liveStatusWords[status]}"`), status);
	}
	ok(html.includes('data-progress="waiting"'));
	ok(line(following(withHead(briefSample, { progress: "working" }))).includes('data-progress="working"'));
});

Deno.test("an idle transcript names the work, says it runs in the background, and holds only its stop", () => {
	const idle = following(standing(briefSample, "idle"));
	const html = line(idle);
	const stop = `aria-label="${liveStopName(briefSample.head.title)}"`;
	ok(html.includes(stop) && opened(idle).includes(stop), "the stop ends what the turn left running");
	ok(html.includes(told(briefSample.head.title, liveProgressWords.idle)), html);
	ok(
		html.includes('class="live-progress-mark live-stop" data-progress="idle"'),
		"the owner's mark is the still stop",
	);
	ok(
		line(following(standing(briefSample, "idle"), "1", false)).includes('data-shape="dots"'),
		"a watcher's mark is dots",
	);
	ok(
		!html.includes("live-step") && html.includes(`<strong class="live-title">${briefSample.head.title}</strong>`),
		html,
	);
});

Deno.test("a closed transcript names the work and says how it ended", () => {
	for (const ending of ENDING_WORDS) {
		const html = line(following(standing(briefSample, { closed: ending })));
		ok(
			html.includes(told(briefSample.head.title, liveProgressWords[ending])),
			ending,
		);
		ok(!html.includes("live-step") && !html.includes("earlier"), ending);
		ok(html.includes(`<strong class="live-title">${briefSample.head.title}</strong>`), html);
	}
});

Deno.test("the opened view draws every form by its body alone", () => {
	const html = opened(following(wholeSample, "1", false));
	// text
	ok(html.includes("The failure is in the retry loop."));
	// diff: the path, each sign, and no button anywhere
	ok(html.includes("src/retry.rs"));
	ok(
		html.includes('data-sign="hunk"') && html.includes('data-sign="remove"') && html.includes('data-sign="add"'),
	);
	// A change's sign is the gutter's, so its line is the code alone.
	ok(
		html.includes('<span data-sign="remove">let tries = 1;') &&
			html.includes('<span data-sign="add">let tries = 3;'),
	);
	// list with each item's state named
	ok(html.includes("reproduce") && html.includes("fix the loop") && html.includes("run the suite"));
	// a tool use: what it was given and what it gave back, exactly
	ok(html.includes('<pre class="live-input">cargo test --workspace</pre>'), html);
	ok(html.includes(
		'<pre class="live-data">test result: FAILED. 1 failed; 211 passed; 0 ignored; 0 measured; 0 filtered out; finished in 4.21s</pre>',
	));
	// data, exactly as given
	ok(html.includes('<pre class="live-data">running 212 tests</pre>'));
	// child
	ok(html.includes(liveChildNamed("terminal")));
	// requests: answered, and waiting
	ok(html.includes("Run the whole suite?") && html.includes("Yes: Go ahead"), html);
	ok(html.includes("Push the fix?") && html.includes(liveAskWaiting), html);
	// trimmed
	ok(html.includes(liveTrimmed));
	ok(!html.includes("disabled"), "nothing looks pressable");
	// What a person asked is their line, and every step the producer took is a row.
	const steps = wholeSample.entries.filter((entry) => entry.voice === "producer").length;
	assertEquals(steps, wholeSample.entries.length - 1, "the sample opens on one person's ask");
	assertEquals(
		count(html, 'data-form="asked"><div class="row them"><span class="avatar-chip"'),
		1,
		"outside a line the ask is the member's who said it, under their name",
	);
	assertEquals(count(html, "live-entry-head"), steps);
	// Each step that holds something is the one button that opens it, and
	// what it holds is drawn whether it is open or not.
	assertEquals(count(html, '<button type="button" class="live-entry-head"'), steps);
	assertEquals(count(html, "aria-expanded="), steps);
	const active = wholeSample.entries.filter((entry) => entry.status === "active");
	const asking =
		active.filter(({ content }) =>
			typeof content === "object" && "request" in content.body && content.body.request.answer == null
		).length;
	const lists = active.filter(({ content }) => typeof content === "object" && "list" in content.body).length;
	ok(active.length > asking + lists && asking > 0, "the sample holds a step under way and a question waiting");
	ok(lists > 0, "the sample holds a plan under way");
	assertEquals(
		count(html, 'data-tail="shown"'),
		active.length - asking - lists,
		"a step under way when the view opens shows its tail, unless it opened by itself",
	);
	// A plan is how the work stands, not output that grows at its foot, so its
	// tail would hide its first items: it stands whole while it works.
	assertEquals(count(html, 'aria-expanded="true"'), asking + lists, "a tail is not the step opened");
	assertEquals(count(html, "inert"), steps - asking - lists, "a fold not opened is not reached");
});

Deno.test("the opened view scrolls in one named region and offers the way back only once something lands below", () => {
	const html = opened(following(wholeSample));
	assertEquals(count(html, 'role="region"'), 1);
	ok(html.includes(`tabindex="0" role="region" aria-label="${liveStepsLabel}"`), html);
	ok(
		html.includes(`<button type="button" class="jump" aria-label="${liveJumpToLatest}"><span>${liveLatest}</span>`),
		html,
	);
});

Deno.test("the opened view says what the store says: asking, a refusal with retry", () => {
	ok(opened({ phase: "asking" }).includes(liveLoading));
	const refused = opened({ phase: "refused", reason: "No." });
	ok(refused.includes("No.") && refused.includes(liveRetry));
	ok(opened(stopped(wholeSample, "paused")).includes("Updates are paused."));
});

Deno.test("a view that leaves the screen keeps what it last drew", () => {
	const live = following(briefSample, "1", false);
	assertEquals(kept(null, null), null);
	// Off screen, the store says nothing, and the last drawing stays.
	assertEquals(kept(live, null), live);
	// Back on screen, the ask is not drawn over what is there.
	assertEquals(kept(live, { phase: "asking" }), live);
	// No hold follows a kept drawing, so it calls nothing.
	const calling = following(briefSample, "1", true);
	assertEquals([kept(calling, null), kept(calling, { phase: "asking" })], [live, live]);
	assertEquals(kept(null, { phase: "asking" }), { phase: "asking" });
	// A refusal is replaced by the ask meant to clear it.
	const refused: Followed = { phase: "refused", reason: "No." };
	assertEquals(kept(refused, { phase: "asking" }), { phase: "asking" });
	// A fresh copy is always drawn.
	const next = following(briefSample, "2");
	assertEquals(kept(live, next), next);
});

Deno.test("a view follows only while its element is near the screen", () => {
	const seen: boolean[] = [];
	let callback: IntersectionObserverCallback | undefined;
	let observed: Element | null = null;
	let disconnected = 0;
	class FakeObserver {
		constructor(run: IntersectionObserverCallback, readonly options: IntersectionObserverInit) {
			callback = run;
			ok(options.rootMargin != null && options.rootMargin !== "0px", "a generous margin");
		}
		observe(target: Element) {
			observed = target;
		}
		disconnect() {
			disconnected++;
		}
	}
	const observer = new FakeObserver(() => {}, { rootMargin: "1px" }) as unknown as IntersectionObserver;
	const element = { parentElement: null } as unknown as Element;
	const stop = watchNear(element, (near) => seen.push(near), FakeObserver as unknown as typeof IntersectionObserver);
	assertEquals(observed, element);
	const entry = (isIntersecting: boolean) => [{ isIntersecting }] as unknown as IntersectionObserverEntry[];
	callback?.(entry(true), observer);
	callback?.(entry(false), observer);
	assertEquals(seen, [true, false]);
	stop();
	assertEquals(disconnected, 1);
	const without: boolean[] = [];
	watchNear(element, (near) => without.push(near), undefined)();
	assertEquals(without, [true]);
});

Deno.test("a record stays at its end only for a reader who is there", () => {
	const at = (scrollTop: number) => ({ scrollHeight: 1000, scrollTop, clientHeight: 400 });
	assertEquals(standsAt(at(600), 600), { following: true, under: true });
	assertEquals(standsAt(at(590), 580), { following: true, under: true }, "a scroll toward the end nears it");
	assertEquals(standsAt(at(590), 600).following, false, "a scroll toward older steps leaves the end");
	assertEquals(standsAt(at(300), 300).following, false);
	assertEquals(standsAt({ scrollHeight: 400, scrollTop: 0, clientHeight: 400 }, 0), {
		following: true,
		under: false,
	});
});

Deno.test("a line with no words of its own draws the turn's outlined text above the card", () => {
	const said = withProse(briefSample, "Looking at the retry loop.");
	const html = line(following(said), noop, false);
	ok(html.includes("Looking at the retry loop."), html);
	ok(html.indexOf("live-prose") < html.indexOf("live-card"), "above the card");
	// Words of its own win, open or closed.
	ok(!line(following(said), noop, true).includes("live-prose"));
	const closed = following(standing(said, { closed: "done" }));
	ok(!line(closed, noop, true).includes("live-prose"));
	// What the work said along the way is no answer, so a line that ended with
	// no words of its own shows none.
	ok(!line(closed, noop, false).includes("live-prose"));
});

Deno.test("the prose is the latest outlined text entry, whatever its label or what follows it", () => {
	const text = (id: number, outlined: boolean, said: string): TranscriptEntry => ({
		id,
		label: "anything",
		voice: "producer",
		title: "t",
		status: "done",
		outlined,
		began: 0,
		ended: 1,
		content: { body: { text: said } },
	});
	const other: TranscriptEntry = { ...text(9, true, "x"), content: "trimmed" };
	const entries = [text(1, true, "first"), text(2, true, "second"), text(3, false, "concealed"), other];
	const html = line(following(withEntries(briefSample, entries)), noop, false);
	ok(html.includes("second") && !html.includes("first") && !html.includes("concealed"), html);
	const none = line(following(withEntries(briefSample, [text(1, false, "concealed"), other])), noop, false);
	ok(!none.includes("live-prose") && !none.includes("concealed"), none);
	ok(!line(following(briefSample), noop, false).includes("live-prose"), "no text entry at all");
});

/** The markup from `from` up to the next tag that closes or opens a button. */
function after(html: string, from: string): string {
	const at = html.indexOf(from);
	ok(at >= 0, `${from} is drawn`);
	return html.slice(at);
}

Deno.test("how work stands is one unit, the mark, the words, then the time, in a card and at the foot", () => {
	const working = following(standing(briefSample, "working"));
	const stop = 'class="live-progress-mark live-stop"';
	const words = `>${liveProgressWords.working}</span></span>`;
	const inOrder = (html: string, parts: readonly string[]) => {
		const unit = after(html, 'class="live-work"');
		const at = parts.map((part) => unit.indexOf(part));
		ok(at.every((place, index) => place >= 0 && (index === 0 || place > (at[index - 1] ?? 0))), unit);
	};
	const card = line(working);
	inOrder(card, [stop, "live-step", words]);
	ok(after(card, 'class="live-work"').includes('data-progress="working"><button type="button"'), "the mark leads");
	const watching = line(following(standing(briefSample, "working"), "1", false));
	ok(
		watching.includes(words) && count(watching, 'class="unseen"') === 1,
		"a reader who only watches sees the same words, told after the work's name",
	);
	ok(!watching.includes(stop), "and holds no stop");
	inOrder(opened(working), [stop, words]);
	const ended = following(standing(wholeSample, { closed: "done" }));
	for (const html of [line(ended), opened(ended)]) {
		inOrder(html, ["live-progress-mark", 'class="live-progress"', 'class="live-total">10s<']);
		ok(!html.includes(stop), "the stop leaves when the work ends, and the time is its total");
	}
});

Deno.test("who does the work stands on the opened view's top line, not at its foot", () => {
	const drawn = frame(following(briefSample, "1", false));
	ok(drawn.form === "reading", "the copy reads");
	const top = renderToStaticMarkup(openedHead(drawn).settings);
	ok(top.includes(`<span class="live-producer">${briefSample.head.producer}</span>`), top);
	const foot = after(opened(following(briefSample, "1", false)), 'class="live-status-bar"');
	ok(!foot.includes("live-producer") && !foot.includes("live-within"), foot);
});

Deno.test("a card holds one mark, at its left edge, and ends in the chevron that says it opens", () => {
	const styles = Deno.readTextFileSync(new URL("../../web/ui/live.css", import.meta.url));
	ok(styles.includes('.live-card[data-form="reading"]::after {'), "the card ends in its opener");
	for (
		const value of [
			following(standing(briefSample, "working")),
			following(standing(wholeSample, { closed: "done" })),
		]
	) {
		const html = line(value);
		assertEquals(count(html, "live-progress-mark"), 1, "one mark says how the card's own work stands");
		const card = after(html, 'class="live-card"');
		ok(card.indexOf("live-progress-mark") < card.indexOf('class="live-meta"'), "and it leads the line");
		ok(!card.includes("data-session"), "the session's state is its own chip's to say");
	}
});

Deno.test("a title cut short of an ask the record no longer keeps says so under the dialog's name", () => {
	const ask = "Why does the reconnect test fail? It fails on slow runners.";
	const bound = "a".repeat(TRANSCRIPT_MAX_TITLE_BYTES - 1);
	const asked = (title: string, kept: boolean): Transcript =>
		withEntries(
			withHead(wholeSample, { title }),
			kept
				? [{ ...wholeSample.entries[0], content: { body: { text: ask } } }, ...wholeSample.entries.slice(1)]
				: wholeSample.entries.filter((entry) => entry.voice !== "person"),
		);
	ok(titleCut(asked(bound, false)), "with no ask kept, a title at its bound was cut and nothing holds the rest");
	ok(!titleCut(asked(bound, true)), "the ask right under the title holds the rest");
	ok(!titleCut(asked("short", false)), "a short title was not cut");
	const rest = (value: Transcript) => {
		const drawn = frame(following(value, "1", false));
		return drawn.form === "reading" ? renderToStaticMarkup(openedHead(drawn).rest) : "";
	};
	ok(rest(asked(bound, false)).includes(liveAskNotKept), "it says the record no longer keeps the ask");
	assertEquals(rest(asked(bound, true)), "", "a kept ask needs no line");
	const head = (rest: string | null) =>
		renderToStaticMarkup(createElement(ModalHead, { title: "Why does the reconnect test fail?", rest }));
	ok(!head(null).includes("data-cut"), "a name that reached the card whole ends as it stands");
	ok(head("where").includes('data-cut=""') && head("where").includes('<span class="clamp-rest">where</span>'));
});
