// How a session's chip comes into the row beside the send. A conversation's
// chips are reached a moment after it opens, since each follows its session
// first, so a chip reached that way is filled in where it stands, as a part
// of the page being drawn. A chip for a bot whose first turn here landed
// while the reader watched is one newcomer among the others, and arrives as
// a member does in the roster. A chip already drawn does not move when the
// row puts it in another place.
import { useLayoutEffect, useRef } from "react";
import { arrive, fillIn } from "../behavior/motion.ts";

/** How one chip comes in, or null for a chip already drawn. */
type ChipEntrance = "arrive" | "fill" | null;

/** How each chip of `names`, in the row's order, comes in. A chip already
 * `drawn` does not. One for a bot `known` when the reader opened the
 * conversation is filled in, and any other arrives. */
export function chipEntrances(
	known: ReadonlySet<string>,
	drawn: ReadonlySet<string>,
	names: readonly string[],
): ChipEntrance[] {
	return names.map((name) => drawn.has(name) ? null : known.has(name) ? "fill" : "arrive");
}

type Seen = { conversation: string | null; known: ReadonlySet<string>; drawn: ReadonlySet<string> };

/** Bring each new chip in `row` in as `chipEntrances` says. `posters` are
 * the bots of `conversation` with a turn there, and `order` the posters of
 * the chips drawn, one to a line in the row's order. */
export function useChipEntrances(
	row: HTMLElement | null,
	conversation: string,
	posters: readonly string[],
	order: string,
): void {
	const seen = useRef<Seen>({ conversation: null, known: new Set(), drawn: new Set() });
	useLayoutEffect(() => {
		if (seen.current.conversation !== conversation) {
			seen.current = { conversation, known: new Set(posters), drawn: new Set() };
		}
		const { known, drawn } = seen.current;
		// The row is first given after the commit that drew its first chips,
		// so those come in once it is.
		if (row == null) return;
		const names = order === "" ? [] : order.split("\n");
		chipEntrances(known, drawn, names).forEach((how, at) => {
			const chip = row.children[at];
			if (chip == null || how == null) return;
			if (how === "fill") fillIn(chip);
			else arrive(chip);
		});
		seen.current = { conversation, known, drawn: new Set(names) };
	}, [row, conversation, posters, order]);
}
