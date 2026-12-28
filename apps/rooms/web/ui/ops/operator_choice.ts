// Which rows of a list take a tick, and the questions that narrow it.

import {
	OPERATOR_OCCUPANCY,
	OPERATOR_ONLY_EMPTY,
	OPERATOR_REFERENCE_KINDS,
	OPERATOR_ROOM_KINDS,
	OPERATOR_VISIBILITIES,
} from "../../../lib/application_data.ts";
import {
	filterTerms,
	type OperatorFilter,
	type OperatorReferenceKind,
	withFilterTerms,
} from "../../../lib/operator_vocabulary.ts";
import {
	operatorFilterEmpty,
	operatorFilterIrc,
	operatorFilterKind,
	operatorFilterListed,
	operatorFilterLocal,
	operatorFilterMembers,
	operatorFilterOccupied,
	operatorFilterPeered,
	operatorFilterPending,
	operatorFilterPrivate,
	operatorFilterUncounted,
	referenceKindLabels,
} from "../../../lib/text/operator.ts";
import { askedNothing, type FilterAnswers, offKey, type Question } from "../list_filter.ts";
import type { RoomsOperatorState } from "./capabilities.ts";

/** The lists whose rows can be ticked. Trouble is cleared as one. */
export const CHOICE_CATEGORIES = [
	"links",
	"registrations",
	"sessions",
	"rooms",
	"references",
	"stewardships",
] as const;
export type ChoiceCategory = typeof CHOICE_CATEGORIES[number];

/** What `of` says of each list. */
export function perList<T>(of: (category: ChoiceCategory) => T): Record<ChoiceCategory, T> {
	return {
		links: of("links"),
		registrations: of("registrations"),
		sessions: of("sessions"),
		rooms: of("rooms"),
		references: of("references"),
		stewardships: of("stewardships"),
	};
}

export interface ListRow {
	/** What names this row and no other in its list. */
	key: string;
	/** What the act on it is asked with. */
	args: readonly string[];
	/** The directory refuses the act on this row, so it takes no tick. */
	fixed: boolean;
	/** How many members are in it now. Missing where this directory does not
	 * know, as with a room that another one runs. */
	members?: number;
}

const named = (args: string[], more: Partial<ListRow> = {}): ListRow => ({
	key: JSON.stringify(args),
	args,
	fixed: false,
	...more,
});

type Lists = { readonly [C in ChoiceCategory]: readonly RoomsOperatorState[C][number][] };

const LIST_ROWS: { readonly [C in ChoiceCategory]: (row: Lists[C][number]) => ListRow } = {
	// The tick stays with the name while what it stands for changes, and the act
	// is for the link or the room as the question showed it.
	links: ({ name, version }) => named([name], { args: [name, version] }),
	registrations: ({ nick, sessionId, you }) => named([nick, sessionId], { fixed: you }),
	sessions: ({ id, you }) => named([id], { fixed: you }),
	rooms: ({ id, kind, members }) =>
		named([id], {
			members: kind === "peered" || kind === "pending-peered" ? undefined : members.length,
		}),
	references: ({ id, you }) => named([id], { fixed: you }),
	stewardships: ({ name, version, bridged, members }) =>
		named([name], { args: [name, version], members, fixed: bridged }),
};

/** One row of `category`, as its list is chosen from. */
export function listRow<C extends ChoiceCategory>(category: C, row: Lists[C][number]): ListRow {
	return LIST_ROWS[category](row);
}

/** The rows of `category`, in the order the directory gave them. */
export function listRows<C extends ChoiceCategory>(state: Lists, category: C): ListRow[] {
	const rows: Lists[C] = state[category];
	return rows.map((row) => listRow(category, row));
}

/** What the act on each of `rows` is asked with. A room chosen while it is
 * empty says so, and the directory keeps it if somebody has joined since. */
export const choiceActs = (rows: readonly ListRow[]) =>
	rows.map(({ args, members }) => members === 0 ? [...args, OPERATOR_ONLY_EMPTY] : args);

type Choices = Extract<Question, { kind: "choices" }>;

/** Each value is the tag the directory gives a row that answers so, and no two
 * questions of one list share one. */
const choicesOf = <Tag extends string>(tags: readonly Tag[], said: Record<Tag, string>): Choices["choices"] =>
	tags.map((value) => ({ value, said: said[value] }));

const visibility: Choices = {
	kind: "choices",
	id: "kind",
	label: operatorFilterKind,
	choices: choicesOf(OPERATOR_VISIBILITIES, { listed: operatorFilterListed, private: operatorFilterPrivate }),
};

const occupancy: Choices = {
	kind: "choices",
	id: "members",
	label: operatorFilterMembers,
	choices: choicesOf(OPERATOR_OCCUPANCY, {
		empty: operatorFilterEmpty,
		occupied: operatorFilterOccupied,
		uncounted: operatorFilterUncounted,
	}),
};

const referenceKind: Choices = {
	kind: "choices",
	id: "kind",
	label: operatorFilterKind,
	choices: choicesOf(OPERATOR_REFERENCE_KINDS, referenceKindLabels),
};

/** The answers that leave one kind of reference in its list. */
export const onlyReferenceKind = (kind: OperatorReferenceKind): FilterAnswers => ({
	...askedNothing,
	off: new Set(OPERATOR_REFERENCE_KINDS.filter((other) => other !== kind).map((other) => offKey("kind", other))),
});

/** The questions that narrow each list. A search answers for the others. */
export const LIST_QUESTIONS: Partial<Record<ChoiceCategory, readonly Choices[]>> = {
	links: [visibility],
	// A directory is steward of its own rooms, so it knows who is in each.
	stewardships: [visibility, {
		...occupancy,
		choices: occupancy.choices.filter(({ value }) => value !== "uncounted"),
	}],
	references: [referenceKind],
	rooms: [
		{
			...visibility,
			choices: choicesOf(OPERATOR_ROOM_KINDS, {
				local: operatorFilterLocal,
				private: operatorFilterPrivate,
				peered: operatorFilterPeered,
				"pending-peered": operatorFilterPending,
				irc: operatorFilterIrc,
			}),
		},
		occupancy,
	],
};

/** Each answer `category` can be narrowed by, as its panel and its filter name
 * it. */
const answersOf = (category: ChoiceCategory) =>
	(LIST_QUESTIONS[category] ?? []).flatMap(({ id, choices }) =>
		choices.map(({ value }) => ({ key: offKey(id, value), term: `-${value}` }))
	);

/** What `category`'s panel shows for `filter`. */
export function filterAnswers(category: ChoiceCategory, filter: OperatorFilter): FilterAnswers {
	const terms = filterTerms(filter, category);
	const off = answersOf(category).filter(({ term }) => terms.includes(term)).map(({ key }) => key);
	return { ...askedNothing, off: new Set(off) };
}

/** `filter` with `category` narrowed by `answers`. */
export function filterBy(category: ChoiceCategory, filter: OperatorFilter, { off }: FilterAnswers): OperatorFilter {
	const terms = answersOf(category).filter(({ key }) => off.has(key)).map(({ term }) => term);
	return withFilterTerms(filter, category, terms);
}
