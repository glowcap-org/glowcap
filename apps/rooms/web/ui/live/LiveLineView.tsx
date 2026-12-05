// A followed object inside a line, drawn from a frame. This follows nothing:
// `LiveLine` supplies the frame and what its two acts do. While the line has
// no words of its own, the object's words are drawn as a message's text is,
// so that when the line takes its text the card is all that changes. The
// card ends in the opener's chevron, which says the whole card opens the
// object's view, where what the card cuts stands whole (`Clamp.tsx`). The
// card holds one mark, at its left edge, for how its own work stands. Whether
// the agent session the work ran in still runs is the session's to say, on
// its chip beside the send and on the opened view's top line. An object
// that is gone draws nothing beside the line's own words, and says it is gone
// in the card's place when the line has none, so no message stands empty.
//
// A card changes as the work goes on, step by step, inside a conversation's
// log, which tells a reader of each line that lands. So the card itself is
// told of only as it lands, and of its changes only the words that say how
// the work stands (`LiveWork.tsx`). Its opener is named by the work and
// described by those same words, so it says how the work stands as this
// reader sees it.
import { liveOpenName } from "../../../lib/text/live.ts";
import { liveGone } from "../../../lib/text/live_opened.ts";
import { RichText } from "../panes/RichText.tsx";
import type { Frame } from "./frame.ts";
import type { LiveLineReading } from "./kind.ts";
import { LiveNote } from "./LiveNote.tsx";
import { LiveWaitingCard } from "./LiveWaiting.tsx";
import { CardWords } from "./LiveWork.tsx";

export function LiveLineView(
	{ frame, words, hasText, onOpen, onReach, onRetry }: {
		frame: Frame<LiveLineReading>;
		/** The id the card gives the words that say how its work stands. */
		words: string;
		/** Whether the line has words of its own. */
		hasText: boolean;
		onOpen: (opener: HTMLElement) => void;
		/** A pointer over the card or focus on it, before it is opened. */
		onReach?: () => void;
		onRetry: () => void;
	},
) {
	switch (frame.form) {
		case "gone":
			return hasText ? null : (
				<div className="live-card" data-form="note">
					<LiveNote note={liveGone} retry={false} onRetry={onRetry} />
				</div>
			);
		case "waiting":
			return <LiveWaitingCard />;
		case "note":
			return (
				<div className="live-card" data-form="note">
					<LiveNote note={frame.note} retry={frame.retry} onRetry={onRetry} />
				</div>
			);
		case "reading":
			return (
				<>
					{!hasText && frame.reading.line.words != null && (
						<div className="live-prose">
							<RichText text={frame.reading.line.words} nick="" />
						</div>
					)}
					<div
						className="live-card"
						data-form="reading"
						data-dim={frame.dim ? "" : undefined}
						aria-live="off"
					>
						<button
							type="button"
							className="live-open"
							aria-label={liveOpenName(frame.reading.title)}
							aria-describedby={words}
							onClick={(event) => onOpen(event.currentTarget)}
							onPointerEnter={onReach}
							onFocus={onReach}
						/>
						<CardWords.Provider value={words}>{frame.reading.line.card}</CardWords.Provider>
						{frame.note != null && <LiveNote note={frame.note} retry={frame.retry} onRetry={onRetry} />}
					</div>
				</>
			);
	}
}
