// The answers being written on an opened view. The view holds them, because a
// broken connection takes the record and its fields away while the view stays.
// One record can ask for several, so the view asks once before it closes.
import { createContext, useCallback, useContext, useEffect, useId, useLayoutEffect, useMemo, useState } from "react";
import { useChangeGroup, useCloseForm } from "../../commitment.tsx";

/** How an answer stands: being written, or sent with no word yet of whether the
 * agent took it. Null once there is nothing to send. */
export type AnswerStanding = "unsent" | "sent" | null;

interface Answer {
	readonly text: string;
	readonly standing: AnswerStanding;
}

interface Answers {
	/** Each answer by the number of the step that asks for it. */
	readonly written: ReadonlyMap<number, Answer>;
	write(entry: number, text: string): void;
	stand(entry: number, standing: AnswerStanding): void;
}

export const AnswerCard = createContext<Answers | null>(null);

const NONE: ReadonlyMap<number, Answer> = new Map();

/** An opened view's answers, and how the view closes, asking first while one
 * stands unsent. A view that opens again starts with none. */
export function useAnswerCard(open: boolean, onClose: () => void): { readonly answers: Answers; close(): void } {
	const group = useId();
	const [written, setWritten] = useState(NONE);
	useEffect(() => {
		if (open) setWritten(NONE);
	}, [open]);
	const write = useCallback(
		(entry: number, text: string) =>
			setWritten((was) => new Map(was).set(entry, { text, standing: was.get(entry)?.standing ?? null })),
		[],
	);
	const stand = useCallback(
		(entry: number, standing: AnswerStanding) =>
			setWritten((was) => {
				const answer = was.get(entry);
				if (answer == null || (answer.standing === standing && standing !== null)) return was;
				const next = new Map(was);
				if (standing === null) next.delete(entry);
				else next.set(entry, { ...answer, standing });
				return next;
			}),
		[],
	);
	const dirty = open && [...written.values()].some((answer) => answer.standing === "unsent");
	useChangeGroup(group, { dirty, discard() {} });
	const answers = useMemo(() => ({ written, write, stand }), [written, write, stand]);
	return { answers, close: useCloseForm(group, onClose) };
}

/** What the reader has written for the step `entry`. A line outside an opened
 * view holds its own. */
export function useAnswer(entry: number): readonly [string, (text: string) => void] {
	const card = useContext(AnswerCard);
	const [own, setOwn] = useState("");
	return card == null ? [own, setOwn] : [card.written.get(entry)?.text ?? "", (text) => card.write(entry, text)];
}

/** Tell the view how the answer to the step `entry` stands. It stays as last
 * told when the field goes with the connection. */
export function useAnswerStanding(entry: number, standing: AnswerStanding): void {
	const stand = useContext(AnswerCard)?.stand;
	useLayoutEffect(() => stand?.(entry, standing), [stand, entry, standing]);
}
