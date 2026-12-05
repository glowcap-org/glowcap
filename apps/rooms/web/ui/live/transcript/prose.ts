// The words a transcript gives a line that has none of its own, while the
// work goes on. The producer marks the steps whose text is part of the
// outline, so the latest of them is what the work has said so far. Once the
// producer has answered, idle or ended, the line's own text is its answer,
// and a line left without one has none.
import type { Transcript, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { isProducing } from "./progress.ts";

/** The text `entry` gives the outline, or null when it gives none. The
 * body's form decides, never the step's label. */
export function outlinedText(entry: TranscriptEntry): string | null {
	const { outlined, content } = entry;
	return outlined && typeof content === "object" && "text" in content.body ? content.body.text : null;
}

/** The latest text a step gave the outline, or null when there is none. */
export function lastSaid(value: Transcript): string | null {
	for (let at = value.entries.length - 1; at >= 0; at--) {
		const text = outlinedText(value.entries[at]);
		if (text != null) return text;
	}
	return null;
}

/** The latest text a step gave the outline, or null when there is none or
 * the producer no longer works. */
export function outlinedProse(value: Transcript): string | null {
	return isProducing(value.head.progress) ? lastSaid(value) : null;
}
