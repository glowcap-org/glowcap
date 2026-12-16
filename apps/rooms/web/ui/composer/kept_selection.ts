// Where the person's caret and selection stand in the message box, kept across
// a change to its text they did not make. Words Rooms gives back fill an empty
// box or follow its message after a blank line, so the text the person had
// stays the start of the box and their selection stays where it was in it. A
// browser moves the caret to the end when the page sets the box's text, so the
// layout pass after that change puts the selection back before it paints.
import { type RefObject, useLayoutEffect, useState } from "react";

/** What keeping a selection needs of the box. */
export type SelectionBox = Pick<
	HTMLTextAreaElement,
	"value" | "selectionStart" | "selectionEnd" | "selectionDirection" | "setSelectionRange"
>;

interface Selection {
	readonly value: string;
	readonly start: number;
	readonly end: number;
	readonly direction: SelectionBox["selectionDirection"];
}

function selectionOf(box: SelectionBox): Selection {
	return { value: box.value, start: box.selectionStart, end: box.selectionEnd, direction: box.selectionDirection };
}

export class SelectionKeeper {
	#kept: Selection | null = null;
	#own: string | null = null;
	/** The person changed the box's text to `text`, so the next change is theirs. */
	own(text: string): void {
		this.#own = text;
	}
	/** The person moved the selection in `box`, or typed there. */
	note(box: SelectionBox): void {
		this.#kept = selectionOf(box);
	}
	/** The text of `box` changed. A change the person did not make, to text
	 * that still starts with what they had, keeps their selection while they
	 * hold the box's focus (`focused`). */
	changed(box: SelectionBox, focused: boolean): void {
		const kept = this.#kept;
		const theirs = this.#own === box.value;
		this.#own = null;
		if (!theirs && focused && kept != null && box.value !== kept.value && box.value.startsWith(kept.value)) {
			box.setSelectionRange(kept.start, kept.end, kept.direction);
		}
		this.#kept = selectionOf(box);
	}
}

/** Keep the person's selection in `field` across each change to `text` they
 * did not make. The composer tells the keeper of each change it makes for
 * them (`own`) and of each selection they make (`note`). */
export function useSelectionKeeper(field: RefObject<HTMLTextAreaElement | null>, text: string): SelectionKeeper {
	const [keeper] = useState(() => new SelectionKeeper());
	useLayoutEffect(() => {
		const box = field.current;
		if (box != null) keeper.changed(box, box.ownerDocument.activeElement === box);
	}, [keeper, field, text]);
	return keeper;
}
