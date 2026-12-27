// Render shared operator facts without loading a protocol client or Host.
import type {
	OperatorPage,
	OperatorReferenceKind,
	snapshotOperator,
	StewardshipRow,
} from "../../../lib/room/client.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { MAX_OPERATOR_PAGE } from "../../../lib/limits.ts";
import { OPERATOR_CATEGORIES, type OperatorCategory } from "../../../lib/operator_vocabulary.ts";

function viewOf(row: StewardshipRow) {
	return {
		name: row.name,
		label: row.label,
		visibility: row.visibility,
		generation: row.generation,
		stewardLink: row.steward,
		managerLink: row.manager,
		bridged: row.bridged,
	};
}

export function operatorStateOf(
	snapshot: Awaited<ReturnType<typeof snapshotOperator>>,
	selection: string,
	search = "",
	referenceKind: OperatorReferenceKind | null = null,
): RoomsOperatorState {
	return {
		selection,
		revision: snapshot.revision,
		totals: snapshot.totals,
		search,
		referenceKind,
		stewardships: snapshot.stewardships.map(viewOf),
		links: snapshot.links,
		registrations: snapshot.registrations,
		sessions: snapshot.sessions,
		rooms: snapshot.rooms,
		references: snapshot.references,
		trouble: snapshot.trouble,
		next: snapshot.next,
		cut: [],
	};
}

/** How many rows of each list a reader is to be shown. */
export type OperatorDepth = Partial<Record<OperatorCategory, number>>;

/** The most rows of one list a reader is shown, 256 pages of them. One start
 * of a reread reads at most that many pages of each list, a reread starts at
 * most three times, and a list longer than that is one to search. */
export const MAX_OPERATOR_ROWS = 256 * MAX_OPERATOR_PAGE;

/** Reads `fresh` on until each list is as long as `want` says, then hands
 * the lists to `keep`, so a reread keeps the rows its reader loaded. That is
 * one read for each page they loaded, and none for a reader who loaded no
 * more. `want` is asked before every page, so it may grow while the read
 * runs. The last asking and `keep` are one step, so no page asked for
 * between them is lost. A null `want` ends the read with nothing kept.
 * The answer is false when the directory changed between two pages: the rows
 * read are of two lists, so none of them is kept. */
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
			keep(fresh);
			return true;
		}
		const page = await nextPage(fresh, category);
		const longer = appendOperatorPage(fresh, page);
		if (longer == null) return false;
		if (page.rows.length === 0) ended.add(category);
		fresh = longer;
	}
	return true;
}

/** `current` with `page` after its rows, or null when the page was read from a
 * directory that has changed since: its rows continue a list that is no longer
 * the one shown, so the list is read again from its start. */
export function appendOperatorPage(current: RoomsOperatorState, page: OperatorPage): RoomsOperatorState | null {
	if (page.revision !== current.revision) return null;
	const next = {
		...current,
		cut: current.cut.filter((category) => category !== page.category),
		next: { ...current.next, [page.category]: page.next },
		totals: { ...current.totals, [page.category]: page.total },
	};
	if (page.category === "stewardships") {
		next.stewardships = [...current.stewardships, ...page.rows.map(viewOf)];
	} else if (page.category === "links") {
		next.links = [...current.links, ...page.rows];
	} else if (page.category === "registrations") {
		next.registrations = [...current.registrations, ...page.rows];
	} else if (page.category === "sessions") {
		next.sessions = [...current.sessions, ...page.rows];
	} else if (page.category === "rooms") {
		next.rooms = [...current.rooms, ...page.rows];
	} else if (page.category === "references") {
		next.references = [...current.references, ...page.rows];
	} else next.trouble = [...current.trouble, ...page.rows];
	return next;
}
