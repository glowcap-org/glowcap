// A transcript inside a line. It reads as a link preview does: the page's
// paper, a hairline, caption type. It is one line whatever the work is doing,
// so a line that holds one never changes height under its reader. The line
// names the work and how it stands. While a step runs it names that step in
// the title's place, and a step the work only said something in is no such
// step, because the line draws those words above the card. The line is the
// one status unit every view draws (`LiveWork.tsx`): the mark at the left
// edge, what the work is, how it stands, and the act that stops it for a
// reader whose copy holds that control.
import { namedAsCode, type Transcript, type TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { ClampLabel } from "../../controls/Clamp.tsx";
import { ControlRefused } from "../control.tsx";
import { useFilledIn } from "../../behavior/text_arrival.ts";
import type { LiveDrawn, LiveStep } from "../kind.ts";
import { LiveWork } from "../LiveWork.tsx";
import { isProducing, progressText, progressWord, tookWhole } from "./progress.ts";
import { outlinedText } from "./prose.ts";
import { useStop } from "./Stop.tsx";
import { titleOf } from "./title.ts";
import { useWaiting, waitingNotice } from "./waiting.ts";

/** The step a line names in its title's place: the newest one while the
 * producer works, unless that step is words the work said, or what a person
 * asked, which is no step of the producer's and which the title already is. */
export function stepNow(value: Transcript): TranscriptEntry | null {
	const newest = value.entries.at(-1);
	if (newest == null || !isProducing(value.head.progress) || newest.voice === "person") return null;
	return outlinedText(newest) == null ? newest : null;
}

/** The step at work as a line or a view names it. */
export function liveStepNow(value: Transcript): LiveStep | null {
	const step = stepNow(value);
	return step == null ? null : { label: step.label, title: step.title, code: namedAsCode(step) };
}

export function TranscriptLine({ value, call, readOnly }: LiveDrawn<Transcript>) {
	const { head } = value;
	const stop = useStop(value, call, readOnly);
	const word = progressWord(head.progress);
	const waiting = useWaiting(value, call != null, word === "waiting", readOnly);
	const latest = stepNow(value);
	const step = word === "waiting" && waitingNotice(latest) === waiting ? null : latest;
	const drawn = useFilledIn<HTMLSpanElement>(step?.id ?? null);
	return (
		<div className="live-body" data-progress={word}>
			<div className="live-head">
				<LiveWork
					progress={word}
					said={word === "waiting" ? waiting : progressText(head.progress)}
					took={tookWhole(value)}
					stop={stop}
					title={titleOf(value)}
				>
					{step == null
						? <ClampLabel as="strong" className="live-title">{titleOf(value)}</ClampLabel>
						: (
							<span className="live-step" data-code={namedAsCode(step) ? "" : undefined} ref={drawn}>
								<ClampLabel className="live-label">{step.label}</ClampLabel>
								<ClampLabel className="live-step-title">{step.title}</ClampLabel>
							</span>
						)}
				</LiveWork>
			</div>
			<ControlRefused press={stop} />
		</div>
	);
}
