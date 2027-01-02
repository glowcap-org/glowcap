// The two things that pop up over the field: the emoji tray and the
// completion list. Each is a row of buttons that puts something into the
// draft, and each keeps the caret where it is, so pressing a row never
// collapses the selection the row is about to replace.
//
// Beside the composer rather than inside it because neither holds state of
// its own: what is open, what is picked, and what a press does are the
// composer's, handed in as props, and the composer stays the one owner of
// the caret these rows must not move.

import { createContext, memo, useContext } from "react";
import { CompletionOption } from "../../controls/Suggest.tsx";
import type { Candidate } from "../../content/complete.ts";
import { PICKER } from "../../content/text.ts";
import { completionsLabel, emojiLabel } from "../../../../lib/text/controls.ts";

/** What a composer adds to its ids: nothing for the conversation's own, and
 * a suffix for one in a dialog over it, so the two never share an id. */
export const ComposerScope = createContext("");

/** The emoji tray: the picker's glyphs, one button each. */
export const EmojiTray = memo(function EmojiTray({ open, onPick }: { open: boolean; onPick: (glyph: string) => void }) {
	return (
		<div
			id={`emojiPop${useContext(ComposerScope)}`}
			className={open ? "emoji-pop show" : "emoji-pop"}
			role="group"
			aria-label={emojiLabel}
		>
			{PICKER.map((glyph) => (
				<button
					key={glyph}
					type="button"
					// Keep the field focused: a mousedown here would otherwise
					// collapse the caret and land the emoji at the end.
					onMouseDown={(e) => e.preventDefault()}
					onClick={() => onPick(glyph)}
				>
					{glyph}
				</button>
			))}
		</div>
	);
});

/** The completion list under a half-typed token: commands, names, rooms,
 * shortcodes. `pick` is the row the keyboard is on. A pointer moving onto
 * a row takes the pick, and a press accepts the row under it. */
export function CompletionList(
	{ candidates, pick, onPick, onAccept }: {
		candidates: readonly Candidate[];
		pick: number;
		onPick: (index: number) => void;
		onAccept: (candidate: Candidate) => void;
	},
) {
	const scope = useContext(ComposerScope);
	return (
		<div
			id={`completePop${scope}`}
			className="complete-pop"
			data-arrival="rise"
			role="listbox"
			aria-label={completionsLabel}
		>
			{candidates.map((candidate, i) => (
				<CompletionOption
					key={candidate.kind + candidate.label}
					id={`complete${scope}-${i}`}
					selected={i === pick}
					// Keep the label and hint separate for a screen reader.
					label={[candidate.label, candidate.hint].filter(Boolean).join(", ")}
					onPick={() => onPick(i)}
					onAccept={() => onAccept(candidate)}
				>
					{candidate.glyph ? <span className="complete-glyph">{candidate.glyph}</span> : null}
					<span className="complete-label">{candidate.label}</span>
					{candidate.hint === undefined ? null : <span className="complete-hint">{candidate.hint}</span>}
				</CompletionOption>
			))}
		</div>
	);
}
