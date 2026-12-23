// What a reader has written for an agent once there is no field to show it in:
// the connection took the record, or the question ended first. The words stay
// to be copied.
import { liveAnswerField, liveAnswerUnsent } from "../../../../lib/text/live_opened.ts";
import type { useAnswerCard } from "./unsent_answers.ts";

export function WrittenAnswers({ written }: Pick<ReturnType<typeof useAnswerCard>["answers"], "written">) {
	return [...written].map(([entry, { text, standing }]) => (
		<WrittenAnswer key={entry} text={text} sent={standing === "sent"} />
	));
}

export function WrittenAnswer({ text, sent = false }: { text: string; sent?: boolean }) {
	return (
		<p className="live-text live-answer">
			<span className="live-label">{sent ? liveAnswerField : liveAnswerUnsent}</span> {text}
		</p>
	);
}
