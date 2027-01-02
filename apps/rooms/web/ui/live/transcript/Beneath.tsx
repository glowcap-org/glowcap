// What a record opened beneath itself, such as a command the agent left
// running: the step that links it, and the foot's list of what still runs.
// Both are drawn by how the object stands, which outlives the step that
// opened it, and either opens the object over the record. The row and the
// foot share one brief follow of each object while the record is open. The
// foot also names the step each object is on, so a reader sees the work move
// there while each step above keeps its one line.
import { type ReactNode, useId } from "react";
import { PROGRESS_OPEN_WORDS } from "../../../../lib/generated/application_data.ts";
import { liveStillRunning } from "../../../../lib/text/live_opened.ts";
import type { Transcript, TranscriptEntry } from "../../../../lib/live/transcript.ts";
import { ClampLabel } from "../../controls/Clamp.tsx";
import type { Opened } from "../../session/following.ts";
import type { Frame } from "../frame.ts";
import type { LiveReading, LiveStep, LiveUnder } from "../kind.ts";
import { OpenedMark, StatusMark } from "../Marks.tsx";

/** The object `entry`'s body links, or null when it links none. */
export function openedBy(entry: TranscriptEntry): Opened | null {
	const { content } = entry;
	if (typeof content !== "object" || !("child" in content.body)) return null;
	return { number: content.body.child.reference, kind: content.body.child.kind };
}

/** The progress words of an object that has not ended. */
export const OPEN_WORDS: ReadonlySet<string> = new Set(PROGRESS_OPEN_WORDS);

function readingOf(standing: Frame | null): LiveReading | null {
	return standing?.form === "reading" ? standing.reading : null;
}

/** One row on the record's grid: the mark, what the producer calls the step,
 * the object's name, and under it the step the object is on when one is
 * given, as one button that opens the object when it can. The step describes
 * the button rather than naming it, so the name stays put as the step moves. */
export function OpensHead(
	{ mark, label, title, now = null, opens }: {
		mark: ReactNode;
		label: string;
		title: ReactNode;
		now?: LiveStep | null;
		opens: ((opener: HTMLElement) => void) | null;
	},
) {
	const step = useId();
	const cells = (
		<>
			{mark}
			<ClampLabel className="live-label">{label}</ClampLabel>
			<ClampLabel className="clamp live-entry-title">{title}</ClampLabel>
			{opens != null && (
				<span className="live-cue" aria-hidden="true">
					<span className="clamp-chevron" />
				</span>
			)}
			{now != null && (
				<span className="live-step live-entry-now" data-code={now.code ? "" : undefined} id={step}>
					<ClampLabel className="live-label">{now.label}</ClampLabel>
					<ClampLabel className="live-step-title">{now.title}</ClampLabel>
				</span>
			)}
		</>
	);
	return opens == null ? <div className="live-entry-head">{cells}</div> : (
		<button
			type="button"
			className="live-entry-head"
			aria-haspopup="dialog"
			aria-describedby={now == null ? undefined : step}
			onClick={(event) => opens(event.currentTarget)}
		>
			{cells}
		</button>
	);
}

/** The step that links `opened`. Until the object is read, the step is named
 * as its producer named it and marked as not yet known, because the producer
 * marked only the step that started the object. A step whose object this
 * page cannot draw keeps the producer's mark. */
export function OpensStep(
	{ entry, opened, under }: {
		entry: TranscriptEntry;
		opened: Opened;
		under: LiveUnder;
	},
) {
	return under.drawStanding(opened, (standing) => {
		const reading = readingOf(standing);
		return (
			<li
				className="live-entry"
				data-form="opens"
				data-status={entry.status}
			>
				<OpensHead
					mark={reading != null
						? <OpenedMark word={reading.progress} stands={reading.stands} />
						: <StatusMark status={standing == null ? entry.status : "pending"} />}
					label={entry.label}
					title={reading?.title ?? entry.title}
					opens={standing == null ? null : (opener) => under.open(opened, opener)}
				/>
			</li>
		);
	});
}

/** The foot's list of the objects `value` opened beneath itself that still
 * run, or wait on someone. An object that ended leaves it, and stays as its
 * step. The list and its heading are drawn only while a row is. */
export function StillRunning({ value, under }: { value: Transcript; under: LiveUnder }) {
	const heading = useId();
	const linked = value.entries.flatMap((entry) => {
		const opened = openedBy(entry);
		return opened == null ? [] : [{ entry, opened }];
	});
	if (linked.length === 0) return null;
	return (
		<section className="live-under" aria-labelledby={heading}>
			<h3 className="live-under-head" id={heading}>{liveStillRunning}</h3>
			<ul className="live-under-list">
				{linked.map(({ entry, opened }) => (
					<Running key={entry.id} entry={entry} opened={opened} under={under} />
				))}
			</ul>
		</section>
	);
}

function Running({ entry, opened, under }: { entry: TranscriptEntry; opened: Opened; under: LiveUnder }) {
	return under.drawStanding(opened, (standing) => {
		const reading = readingOf(standing);
		if (reading == null || !OPEN_WORDS.has(reading.progress)) return null;
		return (
			<li className="live-under-row">
				<OpensHead
					mark={<OpenedMark word={reading.progress} stands={reading.stands} />}
					label={entry.label}
					title={reading.title}
					now={reading.now}
					opens={(opener) => under.open(opened, opener)}
				/>
			</li>
		);
	});
}
