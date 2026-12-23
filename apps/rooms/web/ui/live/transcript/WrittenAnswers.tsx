// What a reader has written for an agent while the view has no field to show it
// in, so a turn that never comes back still leaves the words to copy.
import { liveAnswerUnsent } from "../../../../lib/text/live_opened.ts";
import type { useAnswerCard } from "./unsent_answers.ts";

export function WrittenAnswers({ written }: Pick<ReturnType<typeof useAnswerCard>["answers"], "written">) {
	return [...written].map(([entry, { text }]) => (
		<p key={entry} className="live-text live-answer">
			<span className="live-label">{liveAnswerUnsent}</span> {text}
		</p>
	));
}
