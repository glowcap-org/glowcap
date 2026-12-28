// Reading the operator's lists: their wire forms, the depth a reread keeps,
// and how often a read starts again. A session reads these only through an
// operator link, so this loads with the first such read and a session without
// one never carries it.

import {
	OPERATOR_CATEGORIES,
	type OperatorCategory,
	type OperatorReferenceKind,
} from "../../../../lib/operator_vocabulary.ts";
import { parseOperatorPage, parseOperatorSnapshotJson } from "../../../../lib/operator_snapshot.ts";
import * as z from "zod/mini";
import type { OperatorRetireBatch } from "../../../../lib/operator.ts";
import { nonnegativeSafeInteger } from "../../../../lib/schema.ts";
import { operatorForgetReceiptInvalid } from "../../../../lib/text/operator.ts";
import type { RoomsOperatorState } from "../../ops/capabilities.ts";
import {
	appendOperatorPage,
	MAX_OPERATOR_ROWS,
	type OperatorDepth,
	operatorStateOf,
	readToDepth,
} from "../../ops/operator_projection.ts";

/** How many times one read starts, each later one because the directory
 * changed under the one before. */
const OPERATOR_READS = 3;

/** Reads the lists `query` and `kind` answer, each on to the depth wanted,
 * and hands them to `keep`. A directory that changes between two pages is
 * read again from its start, a bounded number of times. One that never
 * stands still for that long keeps its first page alone, which is of one
 * list and can be loaded on from, with the lists it left short marked. A read that no longer
 * owns the lists keeps nothing. */
export async function readOperatorLists(
	selection: string | null,
	query: string,
	kind: OperatorReferenceKind | null,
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
	 * the pages asked for since. Another search starts from its first page. */
	const wanted = (first: RoomsOperatorState): OperatorDepth | null => {
		if (!directory.current()) return null;
		const shown = directory.shown();
		if (shown == null || shown.search !== first.search || shown.referenceKind !== first.referenceKind) {
			directory.asked.clear();
			return {};
		}
		const depth: OperatorDepth = {};
		for (const category of OPERATOR_CATEGORIES) {
			depth[category] = Math.max(shown[category].length, directory.asked.get(category) ?? 0);
		}
		return depth;
	};
	let first: RoomsOperatorState;
	let starts = 0;
	do {
		const snapshot = parseOperatorSnapshotJson(JSON.stringify(await directory.snapshot()));
		if (selection == null) return;
		first = operatorStateOf(snapshot, selection, query, kind);
		const whole = await readToDepth(
			first,
			() => wanted(first),
			async (state, category) => parseOperatorPage(category, await directory.page(state, category)),
			directory.keep,
		);
		if (whole || !directory.current()) return;
	} while (++starts < OPERATOR_READS);
	const depth = wanted(first) ?? {};
	directory.keep({
		...first,
		cut: OPERATOR_CATEGORIES.filter((category) => first[category].length < (depth[category] ?? 0)),
	});
}

/** Shows the next page of `category` after `shown`, unless the list is at
 * its end or its bound. When the lists changed
 * under the page, the search still wanted is read again one page deeper, and
 * a reread that takes over reads that deep too. A newer search owns the lists
 * instead. A refused reread answered the press, so its page is not asked for
 * again. */
export async function loadOperatorMore(
	shown: RoomsOperatorState,
	category: OperatorCategory,
	asked: Map<OperatorCategory, number>,
	directory: {
		page(): Promise<unknown>;
		/** The lists on the page now. */
		shown(): RoomsOperatorState | null;
		keep(lists: RoomsOperatorState): void;
		/** The search its reader wants now. */
		wanted(): Pick<RoomsOperatorState, "search" | "referenceKind"> | null | undefined;
		reread(): Promise<void>;
	},
): Promise<void> {
	if (shown.next[category] == null || shown[category].length >= MAX_OPERATOR_ROWS) return;
	const longer = appendOperatorPage(shown, parseOperatorPage(category, await directory.page()));
	if (longer != null && directory.shown() === shown) return directory.keep(longer);
	const wanted = directory.wanted();
	if (wanted?.search !== shown.search || wanted.referenceKind !== shown.referenceKind) return;
	asked.set(category, shown[category].length + 1);
	try {
		await directory.reread();
	} catch (error) {
		asked.delete(category);
		throw error;
	}
}

const ForgetReceipt = z.object({
	retired: nonnegativeSafeInteger,
	remaining: nonnegativeSafeInteger,
	refused: z.string(),
});

/** The receipt of erasing `asked` rooms, or why `reply` is not one. A
 * separately held workspace can supply this answer, so it is read as input:
 * its counts cover every room asked, and it names a refusal exactly when
 * rooms remain. */
export function forgetReceiptOf(reply: unknown, asked: number): OperatorRetireBatch | string {
	const parsed = z.safeParse(ForgetReceipt, reply);
	if (!parsed.success) return operatorForgetReceiptInvalid;
	const { retired, remaining, refused } = parsed.data;
	return retired + remaining === asked && (remaining === 0) === (refused === "")
		? parsed.data
		: operatorForgetReceiptInvalid;
}
