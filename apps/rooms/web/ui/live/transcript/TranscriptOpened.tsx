// A transcript in the opened view: every step the copy holds, oldest first,
// on one rail, then the status line at the foot. A note under the title, on
// its column, says once what the record no longer keeps and what the share
// keeps back. A control the share does not include is not in the copy. The
// `stop` control follows the status line's words, and the chip of the
// session the turn runs within stands at the line's right end. A record that
// runs within nothing the view reaches names who does the work on the top
// line beside the dismiss (`Within.tsx`). A request's own control draws its
// answers in its step. Above it, the foot lists what the record opened
// beneath itself that still runs.
import { useRef } from "react";
import { liveDetailsWithheld, liveEarlierGone } from "../../../../lib/text/live_opened.ts";
import type { Transcript, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import type { LiveDrawn } from "../kind.ts";
import { LiveStatus } from "../LiveStatus.tsx";
import { StillRunning } from "./Beneath.tsx";
import { isClosed, progressText, progressWord, tookWhole } from "./progress.ts";
import { Step } from "./Step.tsx";
import { titleOf } from "./title.ts";
import { RequestAsker, RequestCall } from "./Request.tsx";
import { askedTurn } from "../act.ts";
import { useLivePlace } from "../place.ts";
import { useStop } from "./Stop.tsx";
import { WithinChip, withinOf } from "./Within.tsx";
import { useWaiting } from "./waiting.ts";

export function TranscriptStatus({ value, call, under, readOnly }: LiveDrawn<Transcript>) {
	const { head } = value;
	const stop = useStop(value, call, readOnly);
	const within = withinOf(value, under);
	const word = progressWord(head.progress);
	const waiting = useWaiting(value, call != null, word === "waiting", readOnly).said;
	return (
		<LiveStatus
			beneath={under == null ? null : <StillRunning value={value} under={under} />}
			progress={word}
			said={word === "waiting" ? waiting : progressText(head.progress)}
			took={tookWhole(value)}
			stop={stop}
			title={titleOf(value)}
			opens={under != null && (
				within != null
					? <WithinChip opened={within} under={under} />
					: isClosed(head.progress) && under.sessionFallback
			)}
		/>
	);
}

/** What the record no longer keeps and what the share keeps back, or null
 * when it holds every step whole. */
export function recordNotes(value: Transcript): string | null {
	const notes = [
		value.gone > 0 ? liveEarlierGone(value.gone) : null,
		value.entries.some((entry) => entry.content === "withheld") ? liveDetailsWithheld : null,
	].filter((note) => note != null);
	return notes.length > 0 ? notes.join(" ") : null;
}

/** Under the title: the record's notes. */
export function TranscriptDetail({ value }: LiveDrawn<Transcript>) {
	const notes = recordNotes(value);
	return notes == null ? null : <p className="live-missing">{notes}</p>;
}

/** The id of the failure a failed record ended on, or null. */
function endedOn(value: Transcript): number | null {
	if (progressWord(value.head.progress) !== "failed") return null;
	return value.entries.findLast((entry) => entry.status === "failed")?.id ?? null;
}

/** The ids a view drew when it opened. A step after them arrived while the
 * reader watched, so it works a moment before its tail shows. */
function useFirstDrawn(entries: readonly TranscriptEntry[]): ReadonlySet<number> {
	const first = useRef<ReadonlySet<number> | null>(null);
	first.current ??= new Set(entries.map((entry) => entry.id));
	return first.current;
}

export function TranscriptBody({ value, call, under, readOnly }: LiveDrawn<Transcript>) {
	const first = useFirstDrawn(value.entries);
	const ended = endedOn(value);
	const place = useLivePlace();
	const asker = !readOnly && askedTurn(value, place);
	return (
		<RequestCall value={call}>
			<RequestAsker value={asker}>
				<ol className="live-entries">
					{value.entries.map((entry) => (
						<Step
							key={entry.id}
							entry={entry}
							arrived={!first.has(entry.id)}
							endedOn={entry.id === ended}
							under={under}
						/>
					))}
				</ol>
			</RequestAsker>
		</RequestCall>
	);
}
