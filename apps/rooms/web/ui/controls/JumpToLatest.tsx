// The control that takes a reader who scrolled up in a record back to its
// newest content: the conversation's log, and an opened agent line. It
// stands over the region it returns to, at the middle of its foot, and is
// there only while newer content waits below. The place it stands is the
// region's own, so each region places it and this draws it. Pressing it
// hides it, so the keyboard that pressed it moves to the stream it brought to
// its end, as a typing field's does when it goes (`TerminalOpened.tsx`).
import { type RefObject, useRef } from "react";
import { useFocusHandOn } from "../behavior/focus_hand_on.ts";

export function JumpToLatest(
	{ id, label, name, show, stream, onJump }: {
		id?: string;
		/** What the control says. */
		label: string;
		/** What it says it does, when its words alone do not say. */
		name?: string;
		show: boolean;
		/** The stream the control returns to its end, which takes focus. */
		stream: RefObject<HTMLElement | null>;
		onJump: () => void;
	},
) {
	const button = useRef<HTMLButtonElement>(null);
	useFocusHandOn(button, stream, show);
	return (
		<button
			ref={button}
			type="button"
			id={id}
			className={show ? "jump show" : "jump"}
			aria-label={name}
			onClick={onJump}
		>
			<span>{label}</span>
			<span className="jump-arrow" aria-hidden="true" />
		</button>
	);
}
