// How much of a list a reader is looking at, as questions about its rows.
//
// A filter hides rows and does nothing else. It never groups and it never
// reorders. A list says what its questions are and what each row answers, and
// `ListFilter` draws them. `criterionShows` is the only place a single question
// is decided.

/** One answer a question offers, as a value and as the word for it. */
interface Choice {
	value: string;
	/** How this answer is said, both on the control and in what it announces. */
	said: string;
}

/** One question the reader can put to every row.
 *
 * A question with a known set of answers is a list you turn entries off in.
 * One whose answers are whatever a reader types is a field. */
export type Question =
	| { kind: "choices"; id: string; label: string; choices: readonly Choice[] }
	| { kind: "text"; id: string; label: string; placeholder: string };

/** A question, and what a row answers it with. */
export type Criterion<Row> = Question & {
	/** Null where the question does not apply to the row, which stays in view. */
	answer: (row: Row) => string | null;
};

/** What the reader has said, one field per kind of answer rather than one per
 * question.
 *
 * That is what keeps a new question from touching this type. A question with a
 * set of answers turns entries off, a question with a typed answer holds what
 * was typed, and any number of either fits in these two. */
export interface FilterAnswers {
	/** The choices turned off, by `offKey`. Turned off rather than turned on,
	 * because an answer offered for the first time has to arrive in view rather
	 * than already hidden by a choice nobody made. */
	off: ReadonlySet<string>;
	/** What has been typed into each field question, by question. */
	typed: ReadonlyMap<string, string>;
}

/** Nothing asked, which is the list a reader who has not touched this gets. */
export const askedNothing: FilterAnswers = { off: new Set(), typed: new Map() };

/** One turned-off choice, named by the question it belongs to as well as by
 * its own value.
 *
 * Both halves, because two questions may offer the same word and mean
 * different things. The newline is the join: a question's id is one plain
 * word, so it cannot hold one, and the pair is unambiguous. */
export function offKey(criterion: string, value: string): string {
	return criterion + "\n" + value;
}

/** Whether one question is hiding anything. */
function isAsked(criterion: Question, answers: FilterAnswers): boolean {
	if (criterion.kind === "text") return (answers.typed.get(criterion.id) ?? "").trim() !== "";
	return criterion.choices.some((choice) => answers.off.has(offKey(criterion.id, choice.value)));
}

/** Whether anything at all is hiding anything. */
export function anyAsked(criteria: readonly Question[], answers: FilterAnswers): boolean {
	return criteria.some((criterion) => isAsked(criterion, answers));
}

/** Whether one question lets this row through.
 *
 * The one place a single question is decided, which is why a new question of
 * either kind needs no change here.
 *
 * A row whose answer is not one of the offered ones stays in view, so a row
 * does not vanish while the answers a question offers are still catching up
 * with the rows. */
function criterionShows<Row>(criterion: Criterion<Row>, answers: FilterAnswers, row: Row): boolean {
	const answer = criterion.answer(row);
	if (criterion.kind === "text") {
		const needle = (answers.typed.get(criterion.id) ?? "").trim().toLowerCase();
		if (needle === "") return true;
		return answer != null && answer.toLowerCase().includes(needle);
	}
	if (answer == null) return true;
	if (!criterion.choices.some((choice) => choice.value === answer)) return true;
	return !answers.off.has(offKey(criterion.id, answer));
}

/** Whether the list shows this row. Every question has to let it through, and
 * the questions are asked in no particular order because none of them ranks
 * above another. */
export function rowShows<Row>(
	criteria: readonly Criterion<Row>[],
	answers: FilterAnswers,
	row: Row,
): boolean {
	return criteria.every((criterion) => criterionShows(criterion, answers, row));
}

/** Turn one choice off, or back on. */
export function toggleChoice(answers: FilterAnswers, key: string): FilterAnswers {
	const off = new Set(answers.off);
	if (!off.delete(key)) off.add(key);
	return { off, typed: answers.typed };
}

/** Put what has been typed into one field question. */
export function setTyped(answers: FilterAnswers, id: string, value: string): FilterAnswers {
	const typed = new Map(answers.typed);
	if (value === "") typed.delete(id);
	else typed.set(id, value);
	return { off: answers.off, typed };
}
