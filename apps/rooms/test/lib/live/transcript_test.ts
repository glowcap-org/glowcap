// A followed transcript's state is read by a schema made from the kind's own
// words. Samples the kind itself produced must read back whole, so a field the
// schema drops, or one the kind adds, fails here and not in a view.
import { BRIEF_OUTLINE_SAMPLE, WHOLE_FULL_SAMPLE } from "../../../lib/generated/transcript_sample.ts";
import { parseTranscript } from "../../../lib/live/transcript.ts";
import { assert, assertEquals } from "../../support/assert.ts";

/** `sample` with `edit` applied to its parsed state. */
function edited(sample: string, edit: (state: Record<string, unknown>) => void): string {
	const state: Record<string, unknown> = JSON.parse(sample);
	edit(state);
	return JSON.stringify(state);
}

function firstEntry(state: Record<string, unknown>): Record<string, unknown> {
	const { entries } = state;
	assert(Array.isArray(entries) && typeof entries[0] === "object", "the sample holds entries");
	return entries[0];
}

for (const [name, sample] of [["brief", BRIEF_OUTLINE_SAMPLE], ["whole", WHOLE_FULL_SAMPLE]]) {
	Deno.test(`the ${name} sample reads back exactly as the kind wrote it`, () => {
		assertEquals(parseTranscript(sample), JSON.parse(sample));
	});
}

Deno.test("the samples show what a brief and a whole follower hold", () => {
	const brief = parseTranscript(BRIEF_OUTLINE_SAMPLE);
	const whole = parseTranscript(WHOLE_FULL_SAMPLE);
	assert(brief != null && whole != null, "both samples parse");
	assertEquals(
		brief.entries.map((entry) => entry.outlined),
		[true, false],
		"a brief copy holds what was last put in the outline, then the newest step",
	);
	assert(brief.gone > 0, "a brief copy counts the entries it was not shown");
	assertEquals(whole.gone, 0);
	assertEquals(
		new Set(whole.entries.map((entry) => entry.status)),
		new Set(["pending", "active", "done", "failed", "declined"]),
	);
	const contents = [...brief.entries, ...whole.entries].map((entry) =>
		typeof entry.content === "string" ? entry.content : Object.keys(entry.content.body)[0]
	);
	for (const form of ["text", "diff", "list", "request", "child", "data", "withheld", "trimmed"]) {
		assert(contents.includes(form), `a sample holds ${form}`);
	}
});

Deno.test("a state this page cannot read is no transcript", () => {
	const sample = WHOLE_FULL_SAMPLE;
	assertEquals(parseTranscript("not json"), null);
	assertEquals(parseTranscript("[]"), null);
	assertEquals(
		parseTranscript(edited(sample, (state) => {
			firstEntry(state).content = { body: { video: "x" } };
		})),
		null,
		"a body form it does not know",
	);
	assertEquals(
		parseTranscript(edited(sample, (state) => {
			state.extra = 1;
		})),
		null,
		"a field it does not know",
	);
	assertEquals(
		parseTranscript(edited(sample, (state) => {
			firstEntry(state).status = "running";
		})),
		null,
		"a status word it does not know",
	);
	assertEquals(
		parseTranscript(edited(sample, (state) => {
			firstEntry(state).ended = null;
			delete firstEntry(state).title;
		})),
		null,
		"a field it needs is missing",
	);
});

Deno.test("a line reference names a positive id, as the kind's own does", () => {
	const said = (patch: Record<string, unknown>) =>
		parseTranscript(edited(WHOLE_FULL_SAMPLE, (state) => {
			const line = firstEntry(state).said;
			assert(line != null && typeof line === "object", "the sample's first entry names its line");
			Object.assign(line, patch);
		}));
	assert(said({}) != null, "the sample's own reference reads");
	assertEquals(said({ id: 0 }), null, "an id of zero names no line");
	assertEquals(said({ id: -1 }), null, "a negative id names no line");
	assertEquals(said({ extra: 1 }), null, "a field the reference does not have");
});
