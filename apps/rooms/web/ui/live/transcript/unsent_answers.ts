// The answers being written on an opened view. The view holds them, because a
// broken connection takes the record and its fields away while the view stays.
// One record can ask for several, so the view asks once before it closes.
import { createContext, useCallback, useContext, useEffect, useId, useMemo, useState } from "react";
import { useChangeGroup, useCloseForm } from "../../commitment.tsx";

/** How an answer stands: being written, or sent with no word yet of whether the
 * agent took it. Null once there is nothing to send. */
type AnswerStanding = "unsent" | "sent" | null;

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
const NOTHING: Answer = { text: "", standing: null };

/** An opened view's answers, and how the view closes, asking first while one
 * stands unsent. A view that opens again starts with none. */
export function useAnswerCard(open: boolean, onClose: () => void): { readonly answers: Answers; close(): void } {
	const group = useId();
	const answers = useAnswers();
	const { written, clear } = answers;
	useEffect(() => {
		if (open) clear();
	}, [open, clear]);
	const dirty = open && [...written.values()].some((answer) => answer.standing === "unsent");
	useChangeGroup(group, { onConversation: true, dirty, discard() {} });
	return { answers, close: useCloseForm(group, onClose) };
}

function useAnswers(): Answers & { clear(): void } {
	const [written, setWritten] = useState(NONE);
	const clear = useCallback(() => setWritten(NONE), []);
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
	return useMemo(() => ({ written, write, stand, clear }), [written, write, stand, clear]);
}

/** What the reader has written for the step `entry`, how it stands, and how to
 * change either. A line outside an opened view holds its own. */
export function useAnswer(entry: number): Answer & {
	write(text: string): void;
	stand(standing: AnswerStanding): void;
} {
	const own = useAnswers();
	const card = useContext(AnswerCard);
	const { written, write, stand } = card ?? own;
	return {
		...(written.get(entry) ?? NOTHING),
		write: (text) => write(entry, text),
		stand: (standing) => stand(entry, standing),
	};
}
