// The small marks a live object draws. Each one is told apart by its shape,
// so no reader depends on color to know a step failed or finished. A mark
// that stands alone carries its meaning as its accessible name. One that
// stands beside words is decoration.
import type { ReactNode } from "react";
import type { ENDING_WORDS, ENTRY_STATUSES, PROGRESS_OPEN_WORDS } from "../../../lib/generated/application_data.ts";
import { liveStatusWords, liveStopName, liveStopping } from "../../../lib/text/live.ts";
import type { ControlPress } from "./control.tsx";
import { useFilledIn } from "../behavior/text_arrival.ts";

/** How a piece of work stands, in the transcript kind's words, which every
 * kind's mark shares: working, waiting, idle, or how it ended. */
export type ProgressWord = (typeof PROGRESS_OPEN_WORDS)[number] | (typeof ENDING_WORDS)[number];

type Shape = "ring" | "active" | "check" | "cross" | "slash" | "bars" | "square" | "dash" | "dot" | "dots";

const SHAPES: Readonly<Record<Shape, ReactNode>> = {
	ring: <circle cx="12" cy="12" r="7.5" />,
	active: (
		<>
			<circle cx="12" cy="12" r="7.5" />
			<circle cx="12" cy="12" r="2.6" fill="currentColor" stroke="none" />
		</>
	),
	check: <path d="M5 12.6l4.6 4.6L19 7.4" />,
	cross: <path d="M6.5 6.5l11 11M17.5 6.5l-11 11" />,
	slash: (
		<>
			<circle cx="12" cy="12" r="7.5" />
			<path d="M6.7 17.3l10.6-10.6" />
		</>
	),
	bars: <path d="M9 6.5v11M15 6.5v11" />,
	square: <rect x="7" y="7" width="10" height="10" rx="2" fill="currentColor" stroke="none" />,
	dash: <path d="M6 12h12" />,
	dot: <circle cx="12" cy="12" r="3.2" fill="currentColor" stroke="none" />,
	dots: (
		<>
			<circle cx="5.5" cy="12" r="2" fill="currentColor" stroke="none" />
			<circle cx="12" cy="12" r="2" fill="currentColor" stroke="none" />
			<circle cx="18.5" cy="12" r="2" fill="currentColor" stroke="none" />
		</>
	),
};

function Glyph({ shape, label }: { shape: Shape; label?: string }) {
	return (
		<svg
			className="live-mark"
			data-shape={shape}
			viewBox="0 0 24 24"
			width="14"
			height="14"
			fill="none"
			stroke="currentColor"
			strokeWidth="2.2"
			strokeLinecap="round"
			strokeLinejoin="round"
			role={label == null ? undefined : "img"}
			aria-label={label}
			aria-hidden={label == null ? true : undefined}
		>
			{SHAPES[shape]}
		</svg>
	);
}

const STATUS_SHAPES: Readonly<Record<(typeof ENTRY_STATUSES)[number], Shape>> = {
	pending: "ring",
	active: "active",
	done: "check",
	failed: "cross",
	declined: "slash",
};

/** Where a step stands, or an item of a list, whose states are a step's.
 * Something a producer `said` and finished is a dot rather than a check: a
 * check beside every paragraph is a column of ticks that says nothing. */
export function StatusMark(
	{ status, said = false }: { status: (typeof ENTRY_STATUSES)[number]; said?: boolean },
) {
	const shape = said && status === "done" ? "dot" : STATUS_SHAPES[status];
	return (
		<span className="live-status" data-status={status}>
			<Glyph shape={shape} label={liveStatusWords[status]} />
		</span>
	);
}

/** Idle work is still going, out of the producer's hands, so its mark says
 * more is to come rather than that it ended. */
const PROGRESS_SHAPES: Readonly<Record<Exclude<ProgressWord, "working">, Shape>> = {
	waiting: "bars",
	idle: "dots",
	done: "check",
	stopped: "square",
	failed: "cross",
	lost: "dash",
};

/** How an object a step opened stands, as that step's mark on the rail,
 * named in the words the object's own card uses. Working is the mark of a
 * step under way. */
export function OpenedMark({ word, stands }: { word: ProgressWord; stands: string }) {
	return (
		<span className="live-status" data-progress={word}>
			<Glyph shape={word === "working" ? "active" : PROGRESS_SHAPES[word]} label={stands} />
		</span>
	);
}

/** How a whole piece of work stands, beside the words that say it. Working
 * is the page's one progress ring, and the others hold still. A mark that
 * changes is filled in where it stands.
 *
 * For the reader whose copy holds the work's `stop`, the mark is the stop:
 * the ring with the square a stopped piece of work is marked with at its
 * center, as a download that can be cut short draws. Everyone else sees the
 * mark alone, so a row is still one mark. `title` names the work it stops. */
export function ProgressMark(
	{ word, stop = null, title = "" }: { word: ProgressWord; stop?: ControlPress | null; title?: string },
) {
	const drawn = useFilledIn<HTMLButtonElement & HTMLSpanElement>(word);
	if (stop == null) {
		return (
			<span className="live-progress-mark" ref={drawn} data-progress={word} aria-hidden="true">
				{word === "working" ? null : <Glyph shape={PROGRESS_SHAPES[word]} />}
			</span>
		);
	}
	return (
		<button
			type="button"
			ref={drawn}
			className="live-progress-mark live-stop"
			data-progress={word}
			data-busy={stop.busy ? "" : undefined}
			aria-label={stop.busy ? liveStopping : liveStopName(title)}
			aria-disabled={stop.busy || undefined}
			onClick={() => void stop.run("")}
		>
			<span className="live-stop-glyph" aria-hidden="true" />
		</button>
	);
}
