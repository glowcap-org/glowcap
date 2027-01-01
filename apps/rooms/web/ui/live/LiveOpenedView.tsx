// A followed object in the opened view, drawn from a frame. Like the line's
// view it follows nothing. It owns the one region that scrolls, which stays
// at the newest content for a reader who is there, the composer of a kind a
// reader writes to follows it, and the status stands under them, where the
// newest content is.
import { useCallback, useLayoutEffect, useRef } from "react";
import { liveLoading } from "../../../lib/text/live_parts.ts";
import { liveGone, liveJumpToLatest, liveLatest } from "../../../lib/text/live_opened.ts";
import { JumpToLatest } from "../controls/JumpToLatest.tsx";
import { OPEN } from "../behavior/motion.ts";
import { useEndScroll } from "../behavior/end_scroll.ts";
import { LogRowContext, useRowTravel } from "../message/log_row.ts";
import type { Frame } from "./frame.ts";
import { LiveNote } from "./LiveNote.tsx";
import { readRows, type RecordStanding, RecordStood, standRecord, travelRecord } from "./record_travel.ts";

/** The words a frame says in the opened view, where a gone object and a held place are said too. */
function words(frame: Frame): { note: string; retry: boolean } | null {
	switch (frame.form) {
		case "waiting":
			return { note: liveLoading, retry: false };
		case "gone":
			return { note: liveGone, retry: false };
		case "note":
			return frame;
		case "reading":
			return frame.note == null ? null : { note: frame.note, retry: frame.retry };
	}
}

/** What the object exactly is, the words, then the scrolling body, then the
 * composer of a kind a reader writes to, and last the fixed status. The
 * composer follows the region as a conversation's follows its log, and a kind
 * that has one may say how the work stands in its row. The region draws the title's edge once content passes under it, and
 * offers the way back to the end once newer content lands below a reader who
 * left it. */
export function LiveOpenedView({ frame, onRetry }: { frame: Frame; onRetry: () => void }) {
	const reading = frame.form === "reading" ? frame.reading : null;
	const ref = useRef<HTMLDivElement>(null);
	const { under, behind, acts } = useEndScroll(ref, readRows, reading != null);
	const { landed, toEnd } = acts;
	// A card that fills in while the view is still opening is drawn where it
	// ends, since the view's own move is on screen.
	const opened = useRef(-Infinity);
	useLayoutEffect(() => {
		opened.current = performance.now();
	}, []);
	// The rows here answer to this record, and not to the conversation whose
	// line opened it.
	const { stood, answer, row } = useRowTravel(
		acts,
		useCallback(() => performance.now() - opened.current < OPEN.duration ? null : standRecord(ref.current), []),
		useCallback((was: RecordStanding) => {
			if (ref.current != null) travelRecord(ref.current, was);
		}, []),
	);
	const drawn = useRef(reading);
	useLayoutEffect(() => {
		// A record that just arrived opens at its end, with nothing below it.
		if (drawn.current != null && reading !== drawn.current) landed(false);
		drawn.current = reading;
		answer();
	}, [reading, landed, answer]);
	const said = words(frame);
	return (
		<>
			<RecordStood scroll={ref} drawn={reading} into={stood} />
			{reading?.opened.detail != null && <div className="live-detail">{reading.opened.detail}</div>}
			{said != null && <LiveNote note={said.note} retry={said.retry} onRetry={onRetry} spoken />}
			{reading != null && (
				// The record is a region a keyboard reaches, so it and a row wider
				// than the card scroll without a pointer. The way back and the
				// composer follow the region, above the status.
				<div className="live-record" data-arrival="fade">
					<div
						className="live-scroll end-scroll"
						ref={ref}
						tabIndex={0}
						role="region"
						aria-label={reading.opened.label}
						data-under={under ? "" : undefined}
						data-dim={frame.form === "reading" && frame.dim ? "" : undefined}
					>
						<LogRowContext.Provider value={row}>
							<div className="record-body">{reading.opened.body}</div>
						</LogRowContext.Provider>
					</div>
					<div className="scroll-foot">
						<JumpToLatest
							label={liveLatest}
							name={liveJumpToLatest}
							show={behind}
							stream={ref}
							onJump={toEnd}
						/>
						{reading.opened.compose}
					</div>
				</div>
			)}
			{reading != null && reading.opened.status}
		</>
	);
}
