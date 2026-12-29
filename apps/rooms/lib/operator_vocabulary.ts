/** The operator's lists and what narrows them, shared by its clients and the
 * page. Operation verb strings live in protocol_operator.ts, and the words a
 * filter is written in are the directory's (`application_data.ts`). */

import { OPERATOR_REFERENCE_KINDS } from "./application_data.ts";

export const OPERATOR_CATEGORIES = [
	"stewardships",
	"links",
	"registrations",
	"sessions",
	"rooms",
	"references",
	"trouble",
] as const;
export type OperatorCategory = (typeof OPERATOR_CATEGORIES)[number];

export type OperatorReferenceKind = (typeof OPERATOR_REFERENCE_KINDS)[number];

export type OperatorResetScope = "links" | "registrations" | "sessions" | "rooms" | "runtime" | "all";

/** The result of one bulk retire batch. `remaining` counts the rows
 * it left that could still be retired: the rest that match, or the chosen rows
 * a failure kept it from reaching. */
export interface OperatorRetireBatch {
	retired: number;
	remaining: number;
	/** A failure that stopped the batch, otherwise its first row refusal or empty. */
	refused: string;
}

/** Matches Rust's whitespace-delimited operator query. */
export function operatorSearchHasWords(search: string): boolean {
	return /[^\p{White_Space}]/u.test(search);
}

/** What the directory narrows its lists by beside a search: terms parted by
 * spaces, each for one list. `rooms:irc` keeps only the rows with that tag and
 * `rooms:-irc` leaves them out. */
export type OperatorFilter = string;

/** The terms of `filter` for `category`, without its name. */
export function filterTerms(filter: OperatorFilter, category: OperatorCategory): string[] {
	const own = `${category}:`;
	return filter.split(" ").filter((term) => term.startsWith(own)).map((term) => term.slice(own.length));
}

/** `filter` with `terms` as all it says of `category`. */
export function withFilterTerms(
	filter: OperatorFilter,
	category: OperatorCategory,
	terms: readonly string[],
): OperatorFilter {
	const others = filter.split(" ").filter((term) => term !== "" && !term.startsWith(`${category}:`));
	return [...others, ...terms.map((term) => `${category}:${term}`)].join(" ");
}

/** What the reader asked the lists to show. */
export interface OperatorNarrowing {
	search: string;
	filter: OperatorFilter;
}

/** Whether `one` and `other` narrow `category` the same way. */
export function sameList(one: OperatorNarrowing, other: OperatorNarrowing, category: OperatorCategory): boolean {
	return one.search === other.search &&
		filterTerms(one.filter, category).join() === filterTerms(other.filter, category).join();
}

/** Whether `category`'s list is cut down by a search or a filter. A sweep is
 * offered only over such a list, and an empty one says nothing matched. */
export function narrowed(
	category: OperatorCategory,
	{ search, filter }: OperatorNarrowing,
): boolean {
	return operatorSearchHasWords(search) || filterTerms(filter, category).length > 0;
}
