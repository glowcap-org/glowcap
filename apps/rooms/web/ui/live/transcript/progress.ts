// How a transcript's progress reads, from the kind's own words.
import { PROGRESS_CLOSED_WORD } from "../../../../lib/generated/application_data.ts";
import { liveDuration, liveProgressWords } from "../../../../lib/text/live.ts";
import type { Transcript, TranscriptHead } from "../../../../lib/live/transcript.ts";
import type { ProgressWord } from "../Marks.tsx";

/** The word that says how `progress` stands: working, waiting, idle, or how it ended. */
export function progressWord(progress: TranscriptHead["progress"]): ProgressWord {
	return typeof progress === "string" ? progress : progress[PROGRESS_CLOSED_WORD];
}

/** Whether the transcript has ended. */
export function isClosed(progress: TranscriptHead["progress"]): boolean {
	return typeof progress !== "string";
}

/** Whether the producer still works on its own steps. An idle one has
 * answered, and only what it started still runs. */
export function isProducing(progress: TranscriptHead["progress"]): boolean {
	return progress === "working" || progress === "waiting";
}

/** The words a reader sees for `progress`. */
export function progressText(progress: TranscriptHead["progress"]): string {
	return liveProgressWords[progressWord(progress)];
}

/** How long a whole record took, from its first step's start to its last
 * step's end, once it has ended and while it still holds every step. */
export function tookWhole(value: Transcript): string | null {
	if (!isClosed(value.head.progress) || value.gone > 0 || value.entries.length === 0) return null;
	const began = Math.min(...value.entries.map((entry) => entry.began));
	const ended = Math.max(...value.entries.map((entry) => entry.ended ?? entry.began));
	return liveDuration(ended - began);
}
