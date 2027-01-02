// The two things that pop up over the field: the emoji tray and the
// completion list. Each is a row of buttons that puts something into the
// draft, and each keeps the caret where it is, so pressing a row never
// collapses the selection the row is about to replace.
import { createContext, memo, type ReactNode, useContext } from "react";
import { CompletionOption, useCompletionPick } from "../../controls/Suggest.tsx";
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

/** Only the list and the field's active descendant follow the highlight.
 * Keep the field mounted across tokens so the caret stays with the reader. */
export function CompletionField(
	{ candidates, token, children, onAccept }: {
		candidates: readonly Candidate[];
		token: string | null;
		children: (pick: number, step: (delta: number) => void) => ReactNode;
		onAccept: (candidate: Candidate) => void;
	},
) {
	const scope = useContext(ComposerScope);
	const { list, pick, point, step } = useCompletionPick(candidates.length, 0, token);
	return (
		<>
			{candidates.length > 0 && (
				<div
					ref={list}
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
							onPick={() => point(i)}
							onAccept={() => onAccept(candidate)}
						>
							{candidate.glyph ? <span className="complete-glyph">{candidate.glyph}</span> : null}
							<span className="complete-label">{candidate.label}</span>
							{candidate.hint === undefined
								? null
								: <span className="complete-hint">{candidate.hint}</span>}
						</CompletionOption>
					))}
				</div>
			)}
			{children(pick, step)}
		</>
	);
}
