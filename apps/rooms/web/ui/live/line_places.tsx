// Where a line's live objects stand, and the card each stands in while nothing
// is known of it yet. That card is as tall as the head that replaces it
// (`live.css`), so the answer arriving moves nothing. A line draws it
// (`LiveLineView.tsx`), once for each card it will hold while the chunk that
// draws them is on its way (`LiveLines.tsx`), and Settings draws it for a kept
// bot.
import type { ReactNode } from "react";
import { loadingWhat } from "../../../lib/text/page.ts";
import { liveLoading, liveSessionsPart } from "../../../lib/text/live_parts.ts";
import { LoadingLine } from "../controls/Loading.tsx";

/** The same slot waits for the chip code and the first session report. */
export function SessionWait() {
	return <LoadingLine said={loadingWhat(liveSessionsPart)} />;
}

export function LiveWaitingCard() {
	return (
		<div className="live-card" data-form="waiting" data-arrival="fade" aria-live="off">
			<LoadingLine said={liveLoading} />
		</div>
	);
}

/** Under a line's words, or first in a line that has none. */
export function LiveLinesBox({ hasText, children }: { hasText: boolean; children: ReactNode }) {
	return <div className="live-lines" data-wordless={hasText ? undefined : ""}>{children}</div>;
}
