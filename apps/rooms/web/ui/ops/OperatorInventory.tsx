// One list the directory holds, as every operator section draws it: its name
// and count, what it is, its rows or why there are none, the way to more of
// them, and the act that retires all a search matches.

import { type ReactNode, useRef } from "react";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import {
	operatorListCut,
	operatorListFull,
	operatorLoadMore,
	operatorNothingMatches,
} from "../../../lib/text/operator.ts";
import type { Counted } from "../../../lib/text/ops.ts";
import { Button } from "../Button.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useFocusHeir } from "../focus_heir.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import type { OperatorActs } from "./operator_acts.tsx";
import { MAX_OPERATOR_ROWS } from "./operator_projection.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import { narrowed, OPERATOR_CATEGORIES } from "../../../lib/operator_vocabulary.ts";
import { OperatorSweep } from "./OperatorSweep.tsx";
import { Section } from "./Section.tsx";

export interface InventoryWords {
	readonly title: string;
	readonly lead: string;
	/** What an empty list says of the whole directory. */
	readonly empty: string;
	/** The act on every row a search matches, for a list that has one. */
	readonly sweep?: {
		/** The act, in the words of this list: "Release", "Disconnect". */
		readonly act: string;
		/** The same act, done: "Released", "Disconnected". */
		readonly past: string;
		/** What the rows are, plural: "references", "peer sessions". */
		readonly subject: Counted;
		/** What retiring one of these costs, said once in the question. */
		readonly effect: string;
	};
}

export function OperatorInventory(
	{ id, titleId, wellId, category, words, state, acts, scopeReady, before, after, children }: {
		id: string;
		titleId?: string;
		wellId?: string;
		category: OperatorCategory;
		words: InventoryWords;
		state: RoomsOperatorState;
		acts: OperatorActs;
		/** The search box says what these rows answer. */
		scopeReady: boolean;
		before?: ReactNode;
		after?: ReactNode;
		/** The rows, drawn only when there are some. */
		children: ReactNode;
	},
) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const more = `more:${category}`;
	// A row that leaves hands focus to the row that takes its place, and the
	// last page takes Load more with it, so its reader stays at the list's end.
	// The title takes focus from a list left empty. A control that leaves a
	// row still here is that row's to answer for, as a question is.
	const list = useRef<HTMLDivElement>(null);
	/** The rows of the list, without the lists some rows hold. */
	const rows = () =>
		[...list.current?.querySelectorAll("li") ?? []].filter((row) => row.parentElement?.closest("li") == null);
	const kept = useFocusHeir((from: { at: number; row: Element | undefined } | "end") => {
		if (from !== "end" && from.row?.isConnected) return null;
		const all = rows();
		const at = Math.max(0, Math.min(from === "end" ? all.length : from.at, all.length - 1));
		// The rows from that place on, then those before it, nearest first.
		for (const row of [...all.slice(at), ...all.slice(0, at).reverse()]) {
			const controls = row.querySelectorAll<HTMLElement>("button:not(:disabled), a[href]");
			// A row with nothing to press takes focus itself.
			const control = controls[from === "end" ? controls.length - 1 : 0] ??
				(row.matches("[tabindex]") ? row : null);
			if (control != null) return control;
		}
		return document.querySelector<HTMLElement>(`#${CSS.escape(id)} .well-title`);
	});
	/** The row holding `control` and how many rows stand before it. */
	const placeOf = (control: Element) => {
		const all = rows();
		const at = all.findIndex((row) => row.contains(control));
		return { at, row: all[at] };
	};
	return (
		<Section id={id} titleId={titleId} wellId={wellId} title={words.title} count={state.totals[category]}>
			<p className="hint guidance">{words.lead}</p>
			{before}
			{state[category].length === 0
				? <p className="empty">{narrowed(category, state) ? operatorNothingMatches : words.empty}</p>
				: <div className="ops-rows" ref={list} {...kept.each(placeOf)}>{children}</div>}
			{state.next[category] == null
				? null
				: state[category].length >= MAX_OPERATOR_ROWS
				? <p className="hint">{operatorListFull}</p>
				: (
					<div {...kept.from("end")}>
						<div className="actions">
							<Button
								variant="quiet"
								busy={acts.busy(more)}
								// One list loads at a time, so each press hears its own answer.
								disabled={activity.sweeping ||
									OPERATOR_CATEGORIES.some((other) =>
										other !== category && acts.busy(`more:${other}`)
									)}
								onClick={() => acts.run(more, () => session.loadMoreOperator(category))}
							>
								{operatorLoadMore}
							</Button>
						</div>
						{acts.refusal(more)}
						{/* Gone while the list is asked again, so the same answer is heard to be new. */}
						<p className="hint" role="status">
							{state.cut.includes(category) && !acts.busy(more) ? operatorListCut : ""}
						</p>
					</div>
				)}
			{words.sweep != null && (
				<OperatorSweep scopeReady={scopeReady} category={category} {...words.sweep} inventory={state} />
			)}
			{after}
		</Section>
	);
}
