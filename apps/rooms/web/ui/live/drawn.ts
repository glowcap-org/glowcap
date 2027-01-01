// The kinds of live object a line draws a card for, by the word a link names
// each with. A line asks this of its links before the code that draws the
// cards is here, to hold a place for each (`LiveLines.tsx`). How each kind is
// drawn is a row in `kinds.ts`, which loads with that code.
import { TERMINAL_KIND, TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";

const DRAWN = { [TRANSCRIPT_KIND]: true, [TERMINAL_KIND]: true };

/** A word that names a kind a line draws. */
export type DrawnWord = keyof typeof DRAWN;

/** Whether a line draws a card for the kind `word` names. */
export function drawsCard(word: string): word is DrawnWord {
	return Object.hasOwn(DRAWN, word);
}
