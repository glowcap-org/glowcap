// Render shared operator facts without loading a protocol client or Host.
import type { OperatorPage, StewardshipRow } from "../../../../lib/operator/rows.ts";
import type { OperatorSnapshot } from "../../../../lib/operator/snapshot.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { MAX_OPERATOR_PAGE } from "../../../../lib/generated/application_data.ts";
import {
	OPERATOR_CATEGORIES,
	type OperatorCategory,
	type OperatorFilter,
} from "../../../../lib/operator/vocabulary.ts";

function viewOf(row: StewardshipRow) {
	return {
		name: row.name,
		label: row.label,
		visibility: row.visibility,
		version: row.version,
		stewardLink: row.steward,
		managerLink: row.manager,
		bridged: row.bridged,
		members: row.members,
		// Counted from when the answer arrived, so the two clocks need not agree.
		expiresAt: row.expiresIn === null ? null : Date.now() + row.expiresIn,
	};
}

export function operatorStateOf(
	snapshot: OperatorSnapshot,
	selection: string,
	search: string,
	filter: OperatorFilter,
): RoomsOperatorState {
	return {
		selection,
		revision: snapshot.revision.toString(),
		totals: snapshot.totals,
		search,
		filter,
		stewardships: snapshot.stewardships.map(viewOf),
		links: snapshot.links,
		registrations: snapshot.registrations,
		sessions: snapshot.sessions,
		rooms: snapshot.rooms,
		references: snapshot.references,
		trouble: snapshot.trouble,
		next: snapshot.next,
	};
}

/** How many rows of each list a reader is to be shown. */
export type OperatorDepth = Partial<Record<OperatorCategory, number>>;

/** The most rows of one list a reader is shown, 256 pages of them. One start
 * of a reread reads at most that many pages of each list, a reread starts at
 * most three times, and a list longer than that is one to search. */
export const MAX_OPERATOR_ROWS = 256 * MAX_OPERATOR_PAGE;

/** Whether the rows of `category` agree with their count: a list at its end
 * holds every row, and one that goes on holds fewer. A later page already
 * answers for rows that come or go after the rows held. Among the rows held,
 * more leaving than arriving, or the reverse, fails this once the list ends.
 * As many leaving as arriving passes, and so does a held row whose content
 * changed: those are as old as their page until the next read. */
export function operatorListWhole(state: RoomsOperatorState, category: OperatorCategory): boolean {
	const held = state[category].length;
	return state.next[category] == null ? held === state.totals[category] : held < state.totals[category];
}

/** Reads `fresh` on until each list is as long as `want` says, then hands
 * the lists to `keep`, so a reread keeps the rows its reader loaded. That is
 * one read for each page they loaded, and none for a reader who loaded no
 * more. `want` is asked before every page, so it may grow while the read
 * runs. The last asking and `keep` are one step, so no page asked for
 * between them is lost. A null `want` ends the read with nothing kept. A
 * page that adds no row ends its list, so every read makes a list longer.
 * Answers false, with nothing kept, when a list's rows and count disagree. */
export async function readToDepth(
	fresh: RoomsOperatorState,
	want: () => OperatorDepth | null,
	nextPage: (state: RoomsOperatorState, category: OperatorCategory) => Promise<OperatorPage>,
	keep: (lists: RoomsOperatorState) => void,
): Promise<boolean> {
	const ended = new Set<OperatorCategory>();
	/** The first list of `state` still short of `depth`. */
	const short = (state: RoomsOperatorState, depth: OperatorDepth) =>
		OPERATOR_CATEGORIES.find((category) =>
			!ended.has(category) && state.next[category] != null && state[category].length < (depth[category] ?? 0)
		);
	for (let depth = want(); depth != null; depth = want()) {
		const category = short(fresh, depth);
		if (category == null) {
			const lists = fresh;
			if (!OPERATOR_CATEGORIES.every((category) => operatorListWhole(lists, category))) return false;
			keep(lists);
			return true;
		}
		const longer = appendOperatorPage(fresh, await nextPage(fresh, category));
		if (longer[category].length === fresh[category].length) ended.add(category);
		fresh = longer;
	}
	return true;
}

/** `held` with the rows of `more` it does not hold yet. */
function joined<Row>(held: readonly Row[], more: readonly Row[], id: (row: Row) => string): Row[] {
	const seen = new Set(held.map(id));
	return [...held, ...more.filter((row) => !seen.has(id(row)))];
}

/** `current` with `page` after its rows. A page is cut after the last row
 * held, so it continues the list whatever changed in the directory since. A
 * row that moved down the list between the two reads is in both, and stays
 * where it first stood. */
export function appendOperatorPage(current: RoomsOperatorState, page: OperatorPage): RoomsOperatorState {
	const next = {
		...current,
		next: { ...current.next, [page.category]: page.next },
		totals: { ...current.totals, [page.category]: page.total },
	};
	if (page.category === "stewardships") {
		next.stewardships = joined(current.stewardships, page.rows.map(viewOf), (row) => `${row.bridged}:${row.name}`);
	} else if (page.category === "links") {
		next.links = joined(current.links, page.rows, (row) => row.name);
	} else if (page.category === "registrations") {
		next.registrations = joined(current.registrations, page.rows, (row) => row.nick);
	} else if (page.category === "sessions") {
		next.sessions = joined(current.sessions, page.rows, (row) => row.id);
	} else if (page.category === "rooms") {
		next.rooms = joined(current.rooms, page.rows, (row) => row.id);
	} else if (page.category === "references") {
		next.references = joined(current.references, page.rows, (row) => row.id);
	} else {
		// A trouble row keeps its place for as long as it is held.
		next.trouble = [...current.trouble, ...page.rows];
	}
	return next;
}
