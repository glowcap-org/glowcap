// What Help promises a reader can write, held to the parser that reads it.
//
// The writing help renders its examples through the real parser, which is
// what makes it true by construction. This pins the other half of that
// promise: that every example parses whole, and that each one becomes the
// structure its caption says. A caption that promised a list over source the
// parser read as a paragraph would be help teaching the wrong grammar, in the
// one place a reader is told the grammar.
//
// The formatting chords are pure functions of the text and the selection, so
// they are pinned here too, without a textarea. So is the row of keys under an
// empty field, whose slash stands only where a slash lists commands.

import { renderToStaticMarkup } from "react-dom/server";
import { createElement } from "react";
import { RichText } from "../../../web/ui/message/RichText.tsx";
import { readRichText } from "../../../web/ui/content/markdown.ts";
import { composerHint } from "../../../lib/text/writing.ts";
import { writingExamples } from "../../../lib/text/writing_help.ts";
import { liveMessageAgent } from "../../../lib/text/live_opened.ts";
import { slashListsCommands } from "../../../web/ui/content/complete.ts";
import { listedCommands } from "../../../web/ui/live/thread/commands.ts";
import { keyLabel, markerFor, wrapSelection } from "../../../web/ui/chat/composer/keys.ts";
import { assertEquals } from "../../support/assert.ts";
import "../../support/browser_application.ts";
import { fail } from "../../support/fail.ts";

function drawn(text: string): string {
	return renderToStaticMarkup(createElement(RichText, { text, nick: "" }));
}

Deno.test("every writing example parses whole", () => {
	for (const example of writingExamples) {
		for (const { document } of readRichText(example.source)) {
			if (document.degraded !== undefined) {
				fail(`${example.what}: the parser degraded it (${document.degraded})`);
			}
		}
	}
});

Deno.test("each example becomes the structure its caption promises", () => {
	// One mark of the promised structure per example, in the caption's own words.
	const promised: Record<string, readonly string[]> = {
		"Bold, italic, struck out": ["<strong>", "<em>"],
		"Code": ["<code>", "<pre"],
		"A link": ["<a ", "https://ocapn.org"],
		"A list": ["<ul>", "<ol"],
		"Things to do": ["markdown-task"],
		"Quoting someone": ["<blockquote>"],
		"A heading": ["markdown-heading"],
		"A table": ["<table>"],
		"A name": ["mention"],
		"An emoji, by name": ["🚀"],
		"Hidden until pressed": ["spoiler"],
	};
	assertEquals(
		Object.keys(promised).sort(),
		writingExamples.map((example) => example.what).sort(),
		"every example has a promise pinned here, and every promise names an example",
	);
	for (const example of writingExamples) {
		const html = drawn(example.source);
		for (const mark of promised[example.what]) {
			if (!html.includes(mark)) {
				fail(`${example.what}: expected ${JSON.stringify(mark)} in ${JSON.stringify(html)}`);
			}
		}
	}
});

Deno.test("a chord wraps the selection and the same chord takes it off again", () => {
	assertEquals(wrapSelection("say hello there", 4, 9, "**"), { text: "say **hello** there", start: 6, end: 11 });
	// Wrapped, with the markers just outside what is selected.
	assertEquals(wrapSelection("say **hello** there", 6, 11, "**"), { text: "say hello there", start: 4, end: 9 });
	// Wrapped, with the markers inside what is selected.
	assertEquals(wrapSelection("say **hello** there", 4, 13, "**"), { text: "say hello there", start: 4, end: 9 });
	// Nothing selected: the pair, with the caret between them.
	assertEquals(wrapSelection("say ", 4, 4, "`"), { text: "say ``", start: 5, end: 5 });
});

Deno.test("the chords are the command key with B, I, E, and Shift X", () => {
	const press = (key: string, extra: Partial<Parameters<typeof markerFor>[0]> = {}) => ({
		key,
		metaKey: false,
		ctrlKey: false,
		shiftKey: false,
		altKey: false,
		...extra,
	});
	assertEquals(markerFor(press("b", { ctrlKey: true }), false), "**");
	assertEquals(markerFor(press("i", { ctrlKey: true }), false), "*");
	assertEquals(markerFor(press("e", { ctrlKey: true }), false), "`");
	assertEquals(markerFor(press("X", { ctrlKey: true, shiftKey: true }), false), "~~");
	// On Apple hardware the command key is ⌘, and Ctrl is left to the browser.
	assertEquals(markerFor(press("b", { metaKey: true }), true), "**");
	assertEquals(markerFor(press("b", { ctrlKey: true }), true), null);
	// A plain letter, or one with Alt, is typing.
	assertEquals(markerFor(press("b"), false), null);
	assertEquals(markerFor(press("b", { ctrlKey: true, altKey: true }), false), null);
});

Deno.test("the hint spells the command key for the machine it is on", () => {
	assertEquals(keyLabel("mod+B", true), "⌘B");
	assertEquals(keyLabel("mod+B", false), "Ctrl+B");
	assertEquals(keyLabel("mod", true), "⌘");
	assertEquals(keyLabel("Enter", true), "Enter");
});

Deno.test("the slash shows in the hint row and the placeholder only where a slash lists commands", () => {
	const offered = listedCommands([{ name: "plan", description: "Plan the work" }]);
	const fields = [
		{ field: "a room's own field", directory: false, agentCommands: null, slash: true },
		{ field: "a directory conversation", directory: true, agentCommands: null, slash: true },
		{ field: "an agent's session with commands", directory: false, agentCommands: offered, slash: true },
		{ field: "an agent's session with none", directory: false, agentCommands: [], slash: false },
	];
	for (const { field, directory, agentCommands, slash } of fields) {
		const commands = slashListsCommands(agentCommands);
		const keys = composerHint(directory, commands).map((item) => item.key);
		assertEquals(keys.includes("/"), slash, field);
		assertEquals(
			keys.filter((key) => key !== "/"),
			directory ? ["Enter"] : ["Enter", "Shift+Enter", "mod+B", "mod+I"],
			field,
		);
		if (agentCommands != null) assertEquals(liveMessageAgent("ada", commands).includes("/"), slash, field);
	}
});
