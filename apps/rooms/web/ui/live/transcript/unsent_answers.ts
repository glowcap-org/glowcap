// The answers being written on an opened view, which closing it would drop. One
// record can ask for several, so the card counts them and asks once.
import { createContext, useCallback, useContext, useId, useLayoutEffect, useState } from "react";
import { useChangeGroup, useCloseForm } from "../../commitment.tsx";

/** Counts an answer until the returned function runs. */
type HoldAnswer = () => () => void;

export const AnswerCard = createContext<HoldAnswer | null>(null);

/** An opened view's answers: what `AnswerCard` provides, and how the view
 * closes, asking first while an answer stands unsent. */
export function useAnswerCard(onClose: () => void): { readonly hold: HoldAnswer; readonly close: () => void } {
	const group = useId();
	const [held, setHeld] = useState(0);
	const hold = useCallback(() => {
		setHeld((count) => count + 1);
		return () => setHeld((count) => count - 1);
	}, []);
	useChangeGroup(group, { dirty: held > 0, discard() {} });
	return { hold, close: useCloseForm(group, onClose) };
}

/** Count the answer in this field while it is `written` and unsent. */
export function useAnswerOnCard(written: boolean): void {
	const hold = useContext(AnswerCard);
	useLayoutEffect(() => written ? hold?.() : undefined, [written, hold]);
}
