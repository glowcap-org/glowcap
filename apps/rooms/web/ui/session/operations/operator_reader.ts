// Reading the operator's lists: their wire forms and the depth a reread
// keeps. A session reads these only through an operator link, so this loads
// with the first such read and a session without one never carries it.

import {
	OPERATOR_CATEGORIES,
	type OperatorCategory,
	type OperatorFilter,
	type OperatorNarrowing,
	sameList,
} from "../../../../lib/operator_vocabulary.ts";
import { parseOperatorPage, parseOperatorSnapshotJson } from "../../../../lib/operator_snapshot.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import type { RoomsOperatorState } from "../../state/operations/capabilities.ts";
import {
	appendOperatorPage,
	MAX_OPERATOR_ROWS,
	type OperatorDepth,
	operatorListWhole,
	operatorStateOf,
	readToDepth,
} from "../../state/operations/operator_facts.ts";

/** How many times one read starts, each later one because a row came or
 * went between two pages of the one before. */
const OPERATOR_READS = 3;

/** Reads the lists `query` and `filter` answer, each on to the depth wanted,
 * and hands them to `keep`. A read whose pages leave a list's rows and count
 * disagreeing starts again. A directory that never stands still that long is
 * refused, with the lists shown left as they were. A read that no longer
 * owns the lists keeps nothing. */
export async function readOperatorLists(
	selection: string | null,
	query: string,
	filter: OperatorFilter,
	directory: {
		snapshot(): Promise<unknown>;
		page(state: RoomsOperatorState, category: OperatorCategory): Promise<unknown>;
		/** Whether this read still owns the lists. */
		current(): boolean;
		/** The lists on the page now. */
		shown(): RoomsOperatorState | null;
		/** The rows of each list its reader asked for that no read has shown. */
		asked: Map<OperatorCategory, number>;
		keep(lists: RoomsOperatorState): void;
	},
): Promise<void> {
	/** The rows a read of the search `first` answers keeps: those shown, and
	 * the pages asked for since. A list narrowed another way starts from its
	 * first page. */
	const wanted = (first: RoomsOperatorState): OperatorDepth | null => {
		if (!directory.current()) return null;
		const shown = directory.shown();
		const depth: OperatorDepth = {};
		for (const category of OPERATOR_CATEGORIES) {
			if (shown != null && sameList(shown, first, category)) {
				depth[category] = Math.max(shown[category].length, directory.asked.get(category) ?? 0);
			} else directory.asked.delete(category);
		}
		return depth;
	};
	for (let read = 0; read < OPERATOR_READS; read += 1) {
		const snapshot = parseOperatorSnapshotJson(JSON.stringify(await directory.snapshot()));
		if (selection == null) return;
		const first = operatorStateOf(snapshot, selection, query, filter);
		const whole = await readToDepth(
			first,
			() => wanted(first),
			async (state, category) => parseOperatorPage(category, await directory.page(state, category)),
			directory.keep,
		);
		if (whole) return;
	}
	throw new LocalRefusal("operator-lists-moving");
}

/** Shows the next page of `category` after `shown`, unless the list is at
 * its end or its bound. While `onward` says so it reads on to the page after,
 * and shows them all at once. The page continues the list whatever changed, but the
 * rows above it are as old as their read. A page that would leave the
 * list's rows and count disagreeing is not shown: the list is read again to
 * that depth instead. When a reread replaced the lists under the page, the
 * search still wanted is read again one page deeper, and a reread that takes
 * over reads that deep too. A newer search owns the lists instead. A refused
 * reread answered the press and leaves the rows as they were, so its page is
 * not asked for again. */
export async function loadOperatorMore(
	shown: RoomsOperatorState,
	category: OperatorCategory,
	asked: Map<OperatorCategory, number>,
	directory: {
		page(state: RoomsOperatorState): Promise<unknown>;
		/** The lists on the page now. */
		shown(): RoomsOperatorState | null;
		keep(lists: RoomsOperatorState): void;
		/** The search and filter its reader wants now. */
		wanted(): OperatorNarrowing | null;
		reread(): Promise<void>;
	},
	onward: () => boolean = () => false,
): Promise<void> {
	const ends = (lists: RoomsOperatorState) =>
		lists.next[category] == null || lists[category].length >= MAX_OPERATOR_ROWS;
	if (ends(shown)) return;
	let longer = shown;
	do {
		longer = appendOperatorPage(longer, parseOperatorPage(category, await directory.page(longer)));
	} while (!ends(longer) && onward());
	const held = directory.shown() === shown;
	if (held && operatorListWhole(longer, category)) return directory.keep(longer);
	const wanted = directory.wanted();
	if (wanted == null || !sameList(wanted, shown, category)) return;
	asked.set(category, Math.max(shown[category].length + 1, longer[category].length));
	try {
		await directory.reread();
	} catch (error) {
		asked.delete(category);
		throw error;
	}
}
