// The transcript's row in the table of kinds, as a line draws it.
import { parseTranscript, type Transcript } from "../../../../lib/live/transcript.ts";
import { defineLineKind, type LineParts } from "../kind.ts";
import { progressText, progressWord } from "./progress.ts";
import { lastSaid, outlinedProse } from "./prose.ts";
import { titleOf } from "./title.ts";
import { liveStepNow, TranscriptLine } from "./TranscriptLine.tsx";

export const transcriptLine: LineParts<Transcript> = {
	parse: parseTranscript,
	title: titleOf,
	icon: "steps",
	stands: (transcript) => progressText(transcript.head.progress),
	progress: (transcript) => progressWord(transcript.head.progress),
	now: liveStepNow,
	Line: TranscriptLine,
	words: outlinedProse,
	said: lastSaid,
};

export const transcriptKind = defineLineKind(transcriptLine);
