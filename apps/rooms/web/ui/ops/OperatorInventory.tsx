// One list the directory holds, as every operator section draws it: its name
// and count, what it is, its rows or why there are none, the way to more of
// them, and the act that retires all a search matches.

import type { ReactNode } from "react";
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
	// The last page takes Load more with it, and its reader stays at the list's end.
	const kept = useFocusHeir(() => {
		const controls = document.getElementById(id)?.querySelectorAll<HTMLElement>(
			"li[tabindex], li button:not(:disabled), li a[href]",
		);
		return controls?.[controls.length - 1] ?? document.querySelector<HTMLElement>(`#${CSS.escape(id)} .well-title`);
	});
	return (
		<Section id={id} titleId={titleId} wellId={wellId} title={words.title} count={state.totals[category]}>
			<p className="hint guidance">{words.lead}</p>
			{before}
			{state[category].length === 0
				? <p className="empty">{narrowed(category, state) ? operatorNothingMatches : words.empty}</p>
				: children}
			{state.next[category] == null
				? null
				: state[category].length >= MAX_OPERATOR_ROWS
				? <p className="hint">{operatorListFull}</p>
				: (
					<div {...kept.from(null)}>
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
						{state.cut.includes(category) && <p className="hint" role="status">{operatorListCut}</p>}
					</div>
				)}
			{words.sweep != null && (
				<OperatorSweep scopeReady={scopeReady} category={category} {...words.sweep} inventory={state} />
			)}
			{after}
		</Section>
	);
}
