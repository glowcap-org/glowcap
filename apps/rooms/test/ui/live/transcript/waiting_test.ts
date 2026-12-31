// A turn that waits on a question says whom it waits for. The member who
// asked it reads that it waits for their answer, and so does the operator
// whose copy holds an approval's control. Everyone else reads the askers by
// name for a question and the bot's operator for an approval, and the
// session's chip ranks and speaks the same way.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import {
	liveProgressWords,
	liveSessionTitle,
	liveWaitingOnAskers,
	liveWaitingOnOperator,
	liveWaitingOnOriginalAsker,
	liveWaitingOnYou,
} from "../../../../lib/text/live.ts";
import { liveSessionOpenName } from "../../../../lib/text/session_chips.ts";
import {
	liveAnswerUnconfirmed,
	liveSettingUnconfirmed,
	liveStopUnconfirmed,
} from "../../../../lib/text/live_opened.ts";
import { waitForActConfirmation } from "../../../../web/ui/live/act.ts";
import { parseTranscript, type Transcript } from "../../../../lib/live/transcript.ts";
import { WHOLE_FULL_SAMPLE } from "../../../../lib/generated/transcript_sample.ts";
import type { LivePlace } from "../../../../web/ui/live/place.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

const { waitingSaid, waitsOf } = await import("../../../../web/ui/live/transcript/waiting.ts");
const { SessionChipView } = await import("../../../../web/ui/live/SessionStanding.tsx");

const ANN = "a".repeat(32);

function sample(): Transcript {
	const parsed = parseTranscript(WHOLE_FULL_SAMPLE);
	if (parsed == null) throw new Error("the sample parses");
	return { ...parsed, head: { ...parsed.head, room_askers: [ANN] } };
}

/** The sample's open question as a reader whose copy holds no control sees it. */
function withoutControl(transcript: Transcript): Transcript {
	return {
		...transcript,
		entries: transcript.entries.map((entry) => {
			const { content } = entry;
			if (typeof content !== "object" || !("request" in content.body)) return entry;
			return { ...entry, content: { body: { request: { ...content.body.request, control: null } } } };
		}),
	};
}

function room(reader: string): LivePlace {
	return {
		poster: "builder",
		room: "#general",
		reader,
		seatAuthor: reader.toLowerCase() === "ann" ? ANN : "b".repeat(32),
	};
}

Deno.test("an open question waits for its asker's answer, and names its askers to everyone else", () => {
	const asked = withoutControl(sample());
	const waits = waitsOf(asked);
	assertEquals(waits, { question: true, control: false, askers: ["ann"], roomAskers: [ANN] });
	assertEquals(waitingSaid(waits, room("ann")), liveWaitingOnYou, "the asker answers it");
	assertEquals(waitingSaid(waits, room("Ann")), liveWaitingOnYou, "the same room seat can answer");
	assertEquals(waitingSaid(waits, { ...room("ann"), seatAuthor: "b".repeat(32) }), liveWaitingOnOriginalAsker);
	assertEquals(waitingSaid(waits, room("bo")), liveWaitingOnAskers(["ann"]), "another member reads who answers");
	assertEquals(
		waitingSaid(waits, { poster: "builder", room: null, reader: "bo" }),
		liveWaitingOnYou,
		"in a direct conversation the reader is the one who asks",
	);
	assertEquals(liveWaitingOnAskers(["ann"]), "Waiting for ann to answer");
	assertEquals(liveWaitingOnAskers(["ann", "bo", "cy"]), "Waiting for ann, bo or cy to answer");
});

Deno.test("a reader whose copy holds a request's control answers it, and a turn with none open waits on nobody", () => {
	assertEquals(waitingSaid(waitsOf(sample()), room("bo")), liveWaitingOnYou);
	const settled = { ...sample(), entries: sample().entries.filter((entry) => entry.id !== 8) };
	assertEquals(waitsOf(settled), null);
	assertEquals(waitingSaid(null, room("ann")), liveProgressWords.waiting);
	const approval = { question: false, control: false, askers: ["ann"] };
	assertEquals(waitingSaid(approval, room("ann")), liveWaitingOnOperator, "an approval is the operator's");
	assertEquals(liveWaitingOnOperator, "Waiting for the bot’s operator");
});

Deno.test("a waiting chip speaks whom it waits for in place of the bare wait", () => {
	const standing: Parameters<typeof SessionChipView>[0]["standing"] = {
		progress: "waiting",
		said: "Push the fix?",
		asks: false,
		context: null,
		waitsOn: liveWaitingOnAskers(["ann"]),
	};
	const html = renderToStaticMarkup(
		createElement(SessionChipView, {
			poster: "builder",
			room: "#general",
			standing,
			mobile: false,
			onOpen: () => {},
		}),
	);
	const spoken = liveSessionOpenName([
		liveSessionTitle("builder", "#general"),
		liveWaitingOnAskers(["ann"]),
		"Push the fix?",
	]);
	assert(html.includes(`aria-label="${spoken}"`), html);
});

Deno.test("two asks from one member in different spellings name one asker", () => {
	const base = withoutControl(sample());
	const asking = base.entries.find((entry) => entry.said != null);
	if (asking?.said == null) throw new Error("the sample has an entry a member said");
	const again = { ...asking, id: asking.id + 1000, said: { ...asking.said, from: asking.said.from.toUpperCase() } };
	const waits = waitsOf({ ...base, entries: [...base.entries, again] });
	assertEquals(waits?.askers, ["ann"], "one asker, in the spelling first heard");
	assertEquals(waitingSaid(waits, room("bo")), liveWaitingOnAskers(["ann"]));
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
