// How a piece of work stands, as one unit every view draws the same way: the
// mark, the words, and how long it took, on one row and always in that
// order. A line's card, an opened view's foot, and a session's composer all
// draw it here. A card names the work on the same row, between its mark at
// the left edge and the words.
//
// - The mark is the stop for the reader whose copy holds the work's stop,
//   and only while the work is under way (`ProgressMark`). The words still say
//   how the work stands.
// - The time is the total the work took, once it has ended. A copy carries no
//   clock to count from while the work runs.
// - The unit stands where a view grows: at the foot of an opened view, and
//   along a card's one line.
// - The words are the one part a reader is told of as it changes, told whole
//   after the work's name, which takes no room on the page. A card inside a
//   line names the words alone as what describes its opener (`CardWords`),
//   since the opener's own name already says the work's. A
//   unit that repeats what another unit on the screen already says, as a
//   session's foot repeats its newest turn's card, keeps them quiet.
import { createContext, type ReactNode, useContext } from "react";
import type { ControlPress } from "./control.tsx";
import { useFilledIn } from "../behavior/text_arrival.ts";
import { ProgressMark, type ProgressWord } from "./Marks.tsx";

/** The id a line's card gives the words of the work it draws, so the card's
 * opener says how the work stands in the words this reader sees. */
export const CardWords = createContext<string | undefined>(undefined);

export function LiveWork(
	{ children = null, progress, said, took = null, context = null, stop, title, spoken = true }: {
		/** What the work is, which a card draws between the mark and the words. */
		children?: ReactNode;
		/** How the work stands, as the mark draws it, or null while it is ready. */
		progress: ProgressWord | null;
		/** How the work stands, in words. */
		said: string;
		/** How long the whole of the work took, once it has ended. */
		took?: string | null;
		/** How full the context of whoever does the work is, when it says. */
		context?: ReactNode;
		stop: ControlPress | null;
		/** The work's name, which the stop's accessible name carries. */
		title: string;
		/** Whether a reader is told of the words as they change. */
		spoken?: boolean;
	},
) {
	// Words that say the work stands otherwise are filled in, as its mark is.
	const words = useFilledIn<HTMLSpanElement>(said);
	const id = useContext(CardWords);
	return (
		<span className="live-work" data-progress={progress ?? undefined}>
			{progress == null
				? <span className="live-progress-mark" aria-hidden="true" />
				: <ProgressMark word={progress} stop={stop} title={title} />}
			{children}
			<span className="live-meta">
				<span className="live-progress" ref={words} aria-live={spoken ? "polite" : "off"} aria-atomic="true">
					{spoken && <span className="unseen">{title}</span>}
					<span id={id}>{said}</span>
				</span>
				{took != null && <span className="live-total">{took}</span>}
				{context}
			</span>
		</span>
	);
}
