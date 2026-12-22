// A followed object in the opened view, drawn from a frame. Like the line's
// view it follows nothing. It owns the one region that scrolls, which stays
// at the newest content for a reader who is there, the composer of a kind a
// reader writes to follows it, and the status stands under them, where the
// newest content is.
import type { ReactNode } from "react";
import { liveOpenedFallback } from "../../../lib/text/live.ts";
import { liveLoading } from "../../../lib/text/live_parts.ts";
import { liveGone, liveJumpToLatest, liveLatest, liveRecordUnavailable } from "../../../lib/text/live_opened.ts";
import { JumpToLatest } from "../JumpToLatest.tsx";
import type { Frame } from "./frame.ts";
import { LiveNote } from "./LiveNote.tsx";
import { RecordStood } from "./record_travel.ts";
import { useStickToEnd } from "./stick_to_end.ts";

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

/** What the opened card's head says for a frame: the object's title, or a
 * held name until it reads, where the rest of a cut title is, and what a
 * reader sets beside the title. */
export function openedHead(frame: Frame): { title: ReactNode; rest: ReactNode; settings: ReactNode; compact: boolean } {
	const reading = frame.form === "reading" ? frame.reading : null;
	return {
		compact: reading == null,
		title: frame.form === "gone"
			? liveRecordUnavailable
			: reading?.opened.title ?? reading?.title ?? liveOpenedFallback,
		rest: reading?.opened.rest,
		settings: reading?.opened.settings,
	};
}

/** What the object exactly is, the words, then the scrolling body, then the
 * composer of a kind a reader writes to, and last the fixed status. The
 * composer follows the region as a conversation's follows its log, and a kind
 * that has one may say how the work stands in its row. The region draws the title's edge once content passes under it, and
 * offers the way back to the end once newer content lands below a reader who
 * left it. */
export function LiveOpenedView({ frame, onRetry }: { frame: Frame; onRetry: () => void }) {
	const reading = frame.form === "reading" ? frame.reading : null;
	const { ref, onScroll, under, behind, toEnd, stood } = useStickToEnd<HTMLDivElement>(reading);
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
						className="live-scroll"
						ref={ref}
						onScroll={onScroll}
						tabIndex={0}
						role="region"
						aria-label={reading.opened.label}
						data-under={under ? "" : undefined}
						data-dim={frame.form === "reading" && frame.dim ? "" : undefined}
					>
						{reading.opened.body}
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
