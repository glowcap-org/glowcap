// One step of a transcript in the opened view: what it folds, how it is
// named, and how long it says it took. These draw from fixed values with no
// session.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { TRANSCRIPT_MAX_TITLE_BYTES } from "../../../../lib/generated/application_data.ts";
import { liveDuration, liveProgressWords, liveStatusWords } from "../../../../lib/text/live.ts";
import {
	liveAnswerField,
	liveAnswerSend,
	liveAnswerSendUnconfirmed,
	liveAskWaiting,
	liveChoicesLabel,
	liveDecline,
	liveDetailsWithheld,
	liveEarlierGone,
	liveNoOutput,
} from "../../../../lib/text/live_opened.ts";
import type { Transcript, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { liveStepNow, stepNow } from "../../../../web/ui/live/transcript/TranscriptLine.tsx";
import { heldAnswer, Written } from "../../../../web/ui/live/transcript/Request.tsx";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { attributesWith, pressStateOf } from "../../../support/markup.ts";
import { briefSample, following, standing, wholeSample } from "../../../../web/ui/live/sample.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { invariant } from "../../../../lib/invariant.ts";
import { count, ok, opened, withEntries } from "../../../support/live_view.ts";
import { withoutPointerHover } from "../../../support/pointer_hover.ts";
import { initializeApplication } from "../../../support/application.ts";

await initializeApplication();

/** The sample's first step the agent took, which these tests draw as other steps. */
function agentStep(): TranscriptEntry {
	const step = wholeSample.entries.find((entry) => entry.voice === "producer");
	if (step == null) throw new Error("the sample holds a step the agent took");
	return step;
}

/** The sample's request that has no answer. */
const asked = wholeSample.entries.find((entry) =>
	typeof entry.content === "object" && "request" in entry.content.body &&
	entry.content.body.request.answer == null
);
ok(asked != null, "the sample holds a request with no answer");

Deno.test("a step folds what it holds, and opens by itself as a question waiting or the failure a record ended on", () => {
	const step = (status: TranscriptEntry["status"]): TranscriptEntry => ({
		id: 1,
		label: "run",
		title: "make",
		status,
		voice: "producer",
		outlined: false,
		began: 0,
		ended: 1,
		content: { body: { data: "make: *** [all] Error 2" } },
	});
	const done = opened(following(withEntries(wholeSample, [step("done")])));
	ok(done.includes('aria-expanded="false"') && done.includes("inert"), done);
	ok(done.includes("make: *** [all] Error 2"), "a closed fold is still drawn");
	// A failure in a record still at work is one of its steps, not its end.
	const working = opened(following(withEntries(wholeSample, [step("failed")])));
	ok(working.includes('aria-expanded="false"'), working);
	const failed = standing(withEntries(wholeSample, [step("failed"), { ...step("failed"), id: 2 }]), {
		closed: "failed",
	});
	const ended = opened(following(failed));
	assertEquals(count(ended, 'aria-expanded="true"'), 1, "only the failure the record ended on opens");
	ok(ended.lastIndexOf('aria-expanded="true"') > ended.lastIndexOf('aria-expanded="false"'), ended);
	assertEquals(count(ended, "inert"), 1, "the earlier failure stays folded");
	const waiting = opened(following(withEntries(wholeSample, [{ ...asked, status: "active", ended: null }])));
	ok(waiting.includes('aria-expanded="true"') && !waiting.includes("data-tail"), "a question waiting opens whole");
});

Deno.test("a step named by a title cut short opens to its whole first line, and folds only what follows it", () => {
	const cut = "Let me check the current s";
	const filler = "The user wants the status of every command. ".repeat(5);
	const line = `${filler.slice(0, TRANSCRIPT_MAX_TITLE_BYTES - cut.length)}${cut}tatus.`;
	const title = line.slice(0, TRANSCRIPT_MAX_TITLE_BYTES);
	const rest = line.slice(TRANSCRIPT_MAX_TITLE_BYTES);
	ok(title.endsWith("current s") && rest === "tatus.", "the title is cut inside a word");
	const thought = (text: string): TranscriptEntry => ({
		id: 1,
		label: "thought",
		title,
		status: "failed",
		voice: "producer",
		outlined: false,
		began: 0,
		ended: 1,
		content: { body: { text } },
	});
	const shown = (text: string) =>
		opened(following(standing(withEntries(wholeSample, [thought(text)]), { closed: "failed" })));
	const next = shown(`${line}\n\nThen the commands.`);
	ok(next.includes('aria-expanded="true"') && next.includes(line), "the opened row names the whole line");
	ok(next.includes("Then the commands."), next);
	assertEquals(count(next, rest), 1, "the end of the line is never a paragraph of its own");
	// Shown whole, the name carries the mark the clamp reads for its whole form.
	const whole = 'class="clamp live-entry-title" data-whole=""';
	ok(next.includes(whole), "an opened step's name is not marked as shown whole");
	const alone = shown(line);
	ok(alone.includes('aria-expanded="false"'), "a cut name opens even with nothing to fold");
	ok(alone.includes("live-entry-title") && !alone.includes(whole), "a closed step's name is marked as shown whole");
	ok(alone.includes(title) && !alone.includes(line), "a closed row shows the name the producer gave it");
	ok(!alone.includes("live-fold"), "the whole line leaves nothing to fold");
	// The producer shows a tab as a space in the name, and the text keeps it.
	const tabbed = { ...thought(`Plan:\tcheck it.\n\nThen act.`), title: "Plan: check it." };
	const plan = opened(following(standing(withEntries(wholeSample, [tabbed]), { closed: "failed" })));
	assertEquals(count(plan, "check it."), 1, "a name with a tab in its line is not said twice");
	ok(plan.includes("Then act."), plan);
});

Deno.test("a tool use says its input only when its name does not, and says when it gave nothing back", () => {
	const use = (input: string, output: string, ended: number | null): TranscriptEntry => ({
		id: 1,
		label: "run",
		title: "ls -la",
		status: ended == null ? "active" : "done",
		voice: "producer",
		outlined: false,
		began: 0,
		ended,
		content: { body: { exchange: { input, output } } },
	});
	const named = opened(following(withEntries(wholeSample, [use("ls -la", "total 0", 1)])));
	ok(!named.includes("live-input") && named.includes('<pre class="live-data">total 0</pre>'), named);
	const longer = opened(following(withEntries(wholeSample, [use("ls -la\\\n  /tmp", "", 1)])));
	ok(longer.includes('<pre class="live-input">ls -la\\\n  /tmp</pre>') && longer.includes(liveNoOutput), longer);
	// A use under way that has said nothing past its name is one row.
	const quiet = opened(following(withEntries(wholeSample, [use("ls -la", "", null)])));
	assertEquals(count(quiet, "aria-expanded="), 0, quiet);
	ok(!quiet.includes(liveNoOutput));
});

Deno.test("a step is named as code only when it holds code", () => {
	const html = opened(following(wholeSample, "1", false));
	const coded = wholeSample.entries.filter((entry) =>
		typeof entry.content === "object" &&
		("diff" in entry.content.body || "exchange" in entry.content.body || "data" in entry.content.body)
	);
	ok(coded.length > 0 && coded.length < wholeSample.entries.length);
	assertEquals(count(html, "data-code="), coded.length, html);
});

Deno.test("a diff's notes read as notes, apart from its lines", () => {
	const step = agentStep();
	const diff = { body: { diff: { path: "a.rs", patch: "-a\n+b\n\\ The edit did not apply.\n" } } };
	const html = opened(
		following(withEntries(wholeSample, [{ ...step, label: "edit", title: "a.rs", content: diff }])),
	);
	ok(html.includes('<span data-sign="note">The edit did not apply.'), html);
});

Deno.test("a path held to one line keeps its file name, and a diff named for its file says the path once", () => {
	const step = agentStep();
	const path = "apps/rooms/web/ui/live/transcript/Step.tsx";
	const read = opened(
		following(withEntries(wholeSample, [{ ...step, label: "read", title: path, content: "withheld" }])),
	);
	ok(read.includes('<span class="live-name-tail" aria-hidden="true">Step.tsx</span>'), read);
	ok(read.includes(`<span class="unseen">${path}</span>`), "a screen reader hears the path whole, with no gap");
	const diff = { body: { diff: { path, patch: "@@ -1 +1 @@\n-a\n+b\n" } } };
	const named = opened(following(withEntries(wholeSample, [{ ...step, label: "edit", title: path, content: diff }])));
	ok(!named.includes("live-path"), named);
	const other = opened(
		following(withEntries(wholeSample, [{ ...step, label: "edit", title: "tidy", content: diff }])),
	);
	ok(other.includes(`<p class="live-path">${path}</p>`), other);
});

Deno.test("a record that ended says how long the whole of it took, once it holds every step", () => {
	const step = (id: number, began: number, ended: number): TranscriptEntry => ({
		...agentStep(),
		id,
		began,
		ended,
		content: "withheld",
	});
	const steps = [step(1, 1_000, 2_000), step(2, 2_000, 62_000)];
	const closed = standing(withEntries(wholeSample, steps), { closed: "done" });
	ok(opened(following(closed)).includes('<span class="live-total">1m 1s</span>'));
	ok(!opened(following(withEntries(wholeSample, steps))).includes("live-total"), "a record at work has no total");
	ok(!opened(following({ ...closed, gone: 1 })).includes("live-total"), "a record missing steps has no total");
});

Deno.test("a reader who holds a waiting request's control answers it by a choice, by writing, or by declining", () => {
	invariant(typeof asked.content === "object" && "request" in asked.content.body, "the sample's request has a body");
	const request = asked.content.body.request;
	const html = opened(following(withEntries(wholeSample, [asked])));
	for (const choice of request.choices) ok(html.includes(`data-size="small">${choice}</button>`), html);
	ok(html.includes(`>${liveDecline}</button>`) && !html.includes(liveAskWaiting), html);
	ok(!html.includes(liveAnswerField), "a request with choices only takes no writing");
	const row = html.slice(html.indexOf('role="group"'));
	ok(row.slice(0, row.indexOf("</div>")).includes(liveDecline), "declining ends the row of choices");
	const titled = { ...asked, title: request.prompt };
	/** What a request draws as its prompt, or "" when it draws none. */
	const prompt = (html: string) => {
		const at = html.indexOf('<div class="live-text"', html.indexOf('class="live-request"'));
		return at < 0 ? "" : html.slice(at, html.indexOf("</div>", at));
	};
	ok(prompt(opened(following(withEntries(wholeSample, [titled])))) === "", "a prompt the step names is said once");
	const named = opened(following(withEntries(wholeSample, [{ ...asked, title: "Push" }])));
	ok(prompt(named).includes(request.prompt), "a prompt the step does not name is drawn");
	const written = { ...asked, content: { body: { request: { ...request, choices: [], free_text: true } } } };
	const field = opened(following(withEntries(wholeSample, [written])));
	ok(field.includes(`aria-label="${liveAnswerField}"`) && field.includes(liveAnswerSend), field);
	ok(field.includes(`>${liveDecline}</button>`), "a written request can still be declined");
	const bare = { ...asked, content: { body: { request: { ...request, choices: [], free_text: false } } } };
	ok(
		opened(following(withEntries(wholeSample, [bare]))).includes(`>${liveDecline}</button>`),
		"a request with nothing to pick can be declined",
	);
	const watching = opened(following(withEntries(wholeSample, [asked]), "1", false));
	ok(watching.includes(liveAskWaiting) && !watching.includes(liveDecline), "a copy that calls nothing only waits");
});

Deno.test("a request's choices are named by its question, and a pressed one holds them until the copy moves on", () => {
	invariant(typeof asked.content === "object" && "request" in asked.content.body, "the sample's request has a body");
	const request = asked.content.body.request;
	const named = opened(following(withEntries(wholeSample, [{ ...asked, title: "Push" }])));
	const id = /<div class="live-text" id="([^"]+)">/.exec(named)?.[1];
	ok(id != null, named);
	ok(named.includes(`role="group" aria-labelledby="${id}"`), 'a listener hears the question, not only "Choices"');
	const titled = opened(following(withEntries(wholeSample, [{ ...asked, title: request.prompt }])));
	ok(
		titled.includes(`role="group" aria-label="${liveChoicesLabel}"`),
		"a step that names its question keeps the label",
	);
	const held = { entry: asked.id, control: 1, at: 0 };
	assertEquals(heldAnswer(held, asked.id, 1, false), 0, "a call that returned without a refusal still holds");
	assertEquals(heldAnswer(held, asked.id, 2, false), null, "the copy's control changed");
	assertEquals(heldAnswer(held, asked.id, null, false), null, "the copy holds the control no more");
	assertEquals(heldAnswer(held, asked.id, 1, true), null, "a refusal frees the choices");
	assertEquals(heldAnswer(held, asked.id + 1, 1, false), null, "a new request starts free");
	assertEquals(heldAnswer(null, asked.id, 1, false), null);
});

Deno.test("a written answer being sent keeps the keyboard in its field, and another act takes the field away", () => {
	const drawn = (sending: boolean, busy: boolean) => {
		const html = renderToStaticMarkup(
			createElement(Written, { text: "", onText: () => {}, onSend: () => {}, sending, busy }),
		);
		return {
			field: attributesWith(html, `aria-label="${liveAnswerField}"`),
			send: pressStateOf(attributesWith(html, `type="submit"`)),
		};
	};
	const sending = drawn(true, true);
	ok(
		sending.field.has("readonly") && !sending.field.has("disabled"),
		"Enter in the field is the submit, so it stays",
	);
	assertEquals(sending.send, "busy", "the send is in flight, whatever the request's other acts say");
	const other = drawn(false, true);
	ok(other.field.has("disabled") && !other.field.has("readonly"), "a choice or declining holds the field away");
	assertEquals(other.send, "disabled");
	const resting = drawn(false, false);
	ok(!resting.field.has("disabled") && !resting.field.has("readonly"), "a waiting request takes writing");
});

Deno.test("a request that ended with no answer says how it ended and never that it waits", () => {
	const waiting = opened(following(withEntries(wholeSample, [asked]), "1", false));
	ok(waiting.includes(liveAskWaiting), waiting);
	for (
		const [status, explanation] of [
			["declined", liveStatusWords.declined],
			["failed", liveAnswerSendUnconfirmed],
		] as const
	) {
		const ended = { ...asked, status, ended: asked.began + 1 };
		const html = opened(following(standing(withEntries(wholeSample, [ended]), "working")));
		ok(
			!html.includes(liveAskWaiting) && !html.includes(liveProgressWords.waiting) &&
				html.includes(`<p class="live-aside">${explanation}</p>`),
			html,
		);
	}
});

Deno.test("withheld details are said once under the title, and each such step is its one line", () => {
	const steps = briefSample.entries.map((entry) => ({ ...entry, content: "withheld" as const }));
	const html = opened(following(withEntries(briefSample, steps)));
	assertEquals(count(html, liveDetailsWithheld), 1);
	const head = html.slice(
		html.indexOf('<div class="live-detail"><p class="live-missing">'),
		html.indexOf("live-record"),
	);
	ok(
		head.startsWith('<div class="live-detail">') && head.includes(`${liveDetailsWithheld}</p></div>`),
		"the note is a line of the head, on the title's column, not the first line of the steps",
	);
	assertEquals(count(html, 'data-form="row"'), steps.length);
	const whole = opened(following(wholeSample));
	ok(!whole.includes(liveDetailsWithheld) && !whole.includes('data-form="row"'), whole);
});

Deno.test("a step reads as prose only when its producer outlines its text, whatever it calls the step", () => {
	const step = agentStep();
	const drawn = (outlined: boolean) =>
		opened(
			following(
				withEntries(wholeSample, [
					{ ...step, label: "run", title: "make", outlined, content: { body: { text: "make all" } } },
				]),
			),
		);
	ok(drawn(true).includes('data-form="said"'), drawn(true));
	ok(drawn(false).includes('data-form="held"') && drawn(false).includes(">run<"), drawn(false));
});

Deno.test("a step whose text opens with its name never says the name twice", () => {
	const step = agentStep();
	const drawn = (title: string, outlined: boolean, text = "One line.\nAnother.") =>
		opened(following(withEntries(wholeSample, [{ ...step, title, outlined, content: { body: { text } } }])));
	// What the producer said draws its text alone, and leads with a name it does not open with.
	ok(!drawn("One line.", true).includes("live-entry-title"), drawn("One line.", true));
	ok(drawn("A summary", true).includes("live-entry-title"), drawn("A summary", true));
	// A row keeps its name, and folds only what follows it.
	const row = drawn("One line.", false);
	ok(row.includes("live-entry-title") && row.includes("Another."), row);
	assertEquals(count(row, "One line."), 1, row);
	const whole = drawn("One line.", false, "One line.");
	ok(
		!whole.includes("live-fold") && !whole.includes("aria-expanded"),
		"a row whose text is its name holds nothing more",
	);
	const kept = opened(following(withEntries(wholeSample, [{ ...step, title: "One line.", content: "withheld" }])));
	ok(kept.includes("live-entry-title"), kept);
});

Deno.test("the earlier steps a record no longer keeps are counted", () => {
	ok(opened(following(briefSample)).includes(liveEarlierGone(briefSample.gone)));
	assertEquals(wholeSample.gone, 0);
	ok(!opened(following(wholeSample)).includes("live-missing"));
});

Deno.test("a settled step shows how long it took and a live one shows nothing", () => {
	const html = opened(following(wholeSample));
	assertEquals(liveDuration(0), null);
	assertEquals(liveDuration(999), null);
	assertEquals(liveDuration(1400), "1s");
	assertEquals(liveDuration(61_000), "1m 1s");
	assertEquals(liveDuration(3_600_000), "1h");
	assertEquals(liveDuration(5_460_000), "1h 31m");
	const [settled] = wholeSample.entries.filter((entry) => entry.ended != null && entry.voice === "producer");
	ok(!html.includes("live-duration"), "the sample's steps each took under a second");
	const slow = opened(following(withEntries(wholeSample, [{ ...settled, ended: settled.began + 61_000 }])));
	ok(slow.includes('<span class="live-duration">1m 1s</span>'), slow);
	const live = opened(following(withEntries(wholeSample, [{ ...settled, status: "active", ended: null }])));
	ok(!live.includes("live-duration"), live);
});

Deno.test("a line working on a person's ask names no step yet, since the ask is its title", () => {
	const ask = wholeSample.entries.find((entry) => entry.voice === "person");
	const step = wholeSample.entries.find((entry) => entry.voice === "producer" && entry.outlined === false);
	if (ask == null || step == null) throw new Error("the sample opens on an ask and holds a step");
	const working = (entry: TranscriptEntry): Transcript => ({
		...wholeSample,
		head: { ...wholeSample.head, progress: "working" },
		entries: [entry],
	});
	assertEquals(stepNow(working({ ...ask, status: "active", ended: null })), null);
	assertEquals(
		stepNow(working({ ...step, status: "active", ended: null }))?.id,
		step.id,
		"a step of the producer's is named",
	);
});

Deno.test("a card names a step that holds code as code, and a question in words, as its record does", () => {
	const working = (label: string): Transcript => {
		const entry = wholeSample.entries.findLast((entry) => entry.label === label && entry.outlined === false);
		if (entry == null) throw new Error(`the sample holds a ${label}`);
		return {
			...wholeSample,
			head: { ...wholeSample.head, progress: "working" },
			entries: [{ ...entry, status: "active", ended: null }],
		};
	};
	assertEquals(liveStepNow(working("run"))?.code, true, "a command reads as it was typed");
	assertEquals(liveStepNow(working("question"))?.code, false, "a question reads as the agent asked it");
	const run = working("run");
	const withheld: TranscriptEntry = { ...run.entries[0], content: "withheld" };
	assertEquals(
		liveStepNow({ ...run, entries: [withheld] })?.code,
		true,
		"a step the copy holds no body of keeps the command's face",
	);
	const question = working("question");
	const asked: TranscriptEntry = { ...question.entries[0], content: "withheld" };
	assertEquals(
		liveStepNow({ ...question, entries: [asked] })?.code,
		false,
		"a question reads in words though its body is withheld, as a brief copy holds it",
	);
	const css = Deno.readTextFileSync(new URL("../../../../web/ui/styles/live.css", import.meta.url));
	const plain = css.slice(css.indexOf("\n.live-step-title,\n.live-command {"));
	ok(!plain.slice(0, plain.indexOf("}")).includes("font-mono"), "a step's name is not code by default");
	ok(
		css.includes(".live-step[data-code] > .live-step-title,\n.live-command {\n\tfont-family: var(--font-mono);"),
		css,
	);
});

Deno.test("a step's row and a line's card wash under a pointer only, and answer a press", () => {
	const read = (path: string) => Deno.readTextFileSync(new URL(`../../../../web/ui/styles/${path}`, import.meta.url));
	for (
		const [sheet, hover, press] of [
			["live-steps.css", "button.live-entry-head:hover", "button.live-entry-head:active::before {"],
			["live.css", ".live-open:hover", ".live-open:active {"],
		]
	) {
		const css = read(sheet);
		assert(css.includes(hover), `${hover} washes under a pointer`);
		assert(!withoutPointerHover(css).includes(hover), `${hover} keeps no wash after a tap`);
		assert(css.includes(press), `${press} answers a press`);
	}
});
