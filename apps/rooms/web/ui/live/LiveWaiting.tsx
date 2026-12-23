// The card a live object stands in while nothing is known of it yet. It is as
// tall as the head that replaces it (`live.css`), so the answer arriving moves
// nothing. A line draws it (`LiveLineView.tsx`). While the chunk that draws a
// line's views is on its way, a line draws it for each card it will hold
// (`LiveLines.tsx`), and Settings draws it for a kept bot.
import { liveLoading } from "../../../lib/text/live_parts.ts";

export function LiveWaitingCard() {
	return <div className="live-card" data-form="waiting" data-arrival="fade" aria-live="off">{liveLoading}</div>;
}
