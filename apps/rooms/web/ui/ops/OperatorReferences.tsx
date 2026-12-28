// The capability occurrences this server holds, grouped by what
// each one is.
//
// Flat, the list would be a column of nine repeating words with the interesting
// part (who owns it, which room, which member) pushed to the side. An
// operator arrives asking about a kind ("what is holding lines open?"), so the
// kind is the heading and the row is free to lead with its owner. A kind with
// nothing in it is not drawn, so this page stays short on a
// quiet directory and long only where there is something to answer for.
//
// A kind heading is also the way to ask for only that kind, because grouping a
// page of thirty-two rows is not an answer about a directory holding a hundred
// thousand: pressing the kind searches the directory for it, and the section's
// own count then speaks for that kind alone. For the same reason the number
// beside a kind is drawn only while the page holds every matching row. Over
// more than a page it would be counting what was sent.

import { useState } from "react";
import type { OperatorReferenceRow } from "../../../lib/operator.ts";
import type { RoomsOperatorState } from "./capabilities.ts";
import { Button } from "../Button.tsx";
import type { OperatorActs } from "./operator_acts.tsx";
import { type InventoryWords, OperatorInventory } from "./OperatorInventory.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import {
	referenceKindLabels,
	referenceRelease,
	referenceReleaseAsk,
	referenceReleaseEffect,
	referencesEmpty,
	referencesLead,
	referencesSearchFor,
	referencesSweepEffect,
	referencesSweepSubject,
	referencesTitle,
} from "../../../lib/text/ops.ts";
import {
	askingAbout,
	operatorReferenceMember,
	operatorSweepRelease,
	operatorSweepReleased,
} from "../../../lib/text/operator.ts";

/** Every kind the directory can hold, in the order an operator reads them:
 * what people are in, what they are talking through, then the plumbing that
 * carries names and connections. */
const REFERENCE_KINDS: readonly OperatorReferenceRow["kind"][] = [
	"membership",
	"line",
	"upload",
	"foreign-room",
	"pending-peering",
	"registration",
	"offered-inbox",
	"signaling",
	"signal-exchange",
];

const WORDS: InventoryWords = {
	title: referencesTitle,
	lead: referencesLead,
	empty: referencesEmpty,
	sweep: {
		act: operatorSweepRelease,
		past: operatorSweepReleased,
		subject: referencesSweepSubject,
		effect: referencesSweepEffect,
	},
};

/** The key the kind filter's wait and refusal are kept under. Named here, where
 * the answer is drawn, and used by the pane that presses it. */
export const referencesFilterKey = "references:filter";

export function OperatorReferences(
	{ inventory, onFilter, acts, scopeReady }: {
		inventory: RoomsOperatorState;
		/** Ask the directory for one kind alone. */
		onFilter(kind: OperatorReferenceRow["kind"]): void;
		acts: OperatorActs;
		scopeReady: boolean;
	},
) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const rows = inventory.references;
	const whole = rows.length === inventory.totals.references;
	/** The kind whose rows were last asked for, which is the one that waits. */
	const [asked, setAsked] = useState<OperatorReferenceRow["kind"] | null>(null);
	const filtering = acts.busy(referencesFilterKey);
	return (
		<OperatorInventory
			id="operatorReferences"
			category="references"
			words={WORDS}
			state={inventory}
			acts={acts}
			scopeReady={scopeReady}
			before={acts.refusal(referencesFilterKey)}
		>
			{REFERENCE_KINDS.map((kind) => {
				const label = referenceKindLabels[kind];
				const held = rows.filter((row) => row.kind === kind);
				if (held.length === 0) return null;
				return (
					<div className="ops-kind-group" key={kind} data-kind={kind}>
						<p className="ops-kind-head">
							<Button
								variant="link"
								busy={filtering && asked === kind}
								// A search on its way would answer after this one and take
								// the kind with it, and after a refused one the box does not
								// say what the rows answer. The kind waits for either.
								disabled={activity.sweeping || (!scopeReady && !(filtering && asked === kind))}
								title={referencesSearchFor(label.toLowerCase())}
								onClick={() => {
									setAsked(kind);
									onFilter(kind);
								}}
							>
								{label}
							</Button>
							{whole && <span className="ops-kind-count">{held.length}</span>}
						</p>
						<ul className="entries">
							{held.map((row) => {
								const key = `reference:${row.id}`;
								// Under a kind's own heading the row leads with what tells it
								// from its siblings: the room it is in, or the member who
								// holds it.
								const name = row.room !== "" ? row.room : row.member !== "" ? row.member : row.owner;
								return (
									<li className="entry" key={row.id}>
										<div className="entry-head">
											<span className="entry-name">{name}</span>
											{row.room !== "" && row.member !== "" && (
												<span className="entry-meta">
													{operatorReferenceMember(row.member)}
												</span>
											)}
											<div className="actions">
												{acts.asker(
													key,
													referenceReleaseAsk,
													askingAbout(referenceReleaseAsk, name),
												)}
											</div>
										</div>
										<p className="hint">{row.detail}</p>
										{acts.confirm(key, {
											say: referenceReleaseEffect,
											label: referenceRelease,
											request: () => session.releaseOperatorReference(row.id),
											about: name,
										})}
									</li>
								);
							})}
						</ul>
					</div>
				);
			})}
		</OperatorInventory>
	);
}
