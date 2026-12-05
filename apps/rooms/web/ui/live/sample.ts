// Values for drawing a transcript with no session: the two states the kind
// itself generated, read back, and changed one field at a time. The kitchen
// sink and the tests both draw from here, so neither writes state by hand.
import { invariant } from "../../../lib/invariant.ts";
import { BRIEF_OUTLINE_SAMPLE, WHOLE_FULL_SAMPLE } from "../../../lib/live/transcript_sample.ts";
import { parseTranscript, type Transcript, type TranscriptHead } from "../../../lib/live/transcript.ts";
import type { Followed } from "../session/managed/following.ts";
import { isClosed } from "./transcript/progress.ts";

function read(state: string): Transcript {
	const value = parseTranscript(state);
	invariant(value != null, "a generated transcript sample reads back");
	return value;
}

/** What a line holds: what the transcript last gave the outline, its newest
 * step, and a count of the rest. */
export const briefSample: Transcript = read(BRIEF_OUTLINE_SAMPLE);
/** What the opened view holds: every step. */
export const wholeSample: Transcript = read(WHOLE_FULL_SAMPLE);

/** `value` with its head's fields replaced. */
export function withHead(value: Transcript, head: Partial<TranscriptHead>): Transcript {
	return { ...value, head: { ...value.head, ...head } };
}

/** `value` standing at `progress`. A closed record stops nothing. */
export function standing(value: Transcript, progress: TranscriptHead["progress"]): Transcript {
	return withHead(value, isClosed(progress) ? { progress, stop: null } : { progress });
}

/** A copy of `value` as a store would hold it while the object is followed,
 * over a hold that calls its controls or one that only reads. */
export function following(value: Transcript, revision = "1", calls = true): Followed {
	return { phase: "following", copy: { revision, state: JSON.stringify(value) }, calls };
}

/** The same copy once the follow has stopped for `stopped`. */
export function stopped(value: Transcript | null, stop: Extract<Followed, { phase: "stopped" }>["stopped"]): Followed {
	return {
		phase: "stopped",
		stopped: stop,
		copy: value == null ? null : { revision: "1", state: JSON.stringify(value) },
	};
}

/** `value` whose latest step in the outline says `text`. */
export function withProse(value: Transcript, text: string): Transcript {
	const said = value.entries.findLastIndex((entry) => entry.outlined);
	invariant(said !== -1, "the sample holds a step in the outline");
	const entries = value.entries.map((entry, at) => at === said ? { ...entry, content: { body: { text } } } : entry);
	return { ...value, entries };
}
