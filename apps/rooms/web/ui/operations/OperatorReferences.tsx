// The capability occurrences this server holds, grouped by what
// each one is.
//
// Flat, the list would be a column of repeating words with the interesting
// part (who owns it, which room, which member) pushed to the side. An
// operator arrives asking about a kind ("who is still in a room?"), so the
// kind is the heading and the row is free to lead with its owner. A kind with
// nothing in it is not drawn, so this page stays short on a
// quiet directory and long only where there is something to answer for.
//
// A kind heading is also the way to ask for only that kind, because grouping a
// page of thirty-two rows is not an answer about a directory holding a hundred
// thousand: pressing the kind answers the section's own filter with it alone,
// and the section's count then speaks for that kind. For the same reason the number
// beside a kind is drawn only while the page holds every matching row. Over
// more than a page it would be counting what was sent.

import { useState } from "react";
import { OPERATOR_REFERENCE_KINDS } from "../../../lib/generated/application_data.ts";
import type { OperatorReferenceKind } from "../../../lib/operator/vocabulary.ts";
import type { RoomsOperatorState } from "../state/operations/capabilities.ts";
import { Button } from "../controls/Button.tsx";
import type { OperatorActs } from "./operator_acts.tsx";
import type { OperatorChoice } from "./OperatorChoice.tsx";
import { type InventoryWords, OperatorInventory } from "./OperatorInventory.tsx";
import { OperatorRowHead } from "./OperatorRow.tsx";
import { onlyReferenceKind } from "./operator_choice.ts";
import { useSessionActs } from "../session/acts.ts";
import { useOperatorActivity } from "./operator_activity.tsx";
import {
	operatorReferenceMember,
	operatorYours,
	referenceKindLabels,
	referenceRelease,
	referenceReleaseAsk,
	referenceReleaseEffect,
	referencesEmpty,
	referencesLead,
	referencesRetiring,
	referencesShowOnly,
	referencesTitle,
} from "../../../lib/text/operator.ts";
import { askingAbout } from "../../../lib/text/ops.ts";

const WORDS: InventoryWords = {
	title: referencesTitle,
	lead: referencesLead,
	empty: referencesEmpty,
};

export function OperatorReferences(
	{ inventory, acts, choice, scopeReady }: {
		inventory: RoomsOperatorState;
		acts: OperatorActs;
		choice: OperatorChoice;
		scopeReady: boolean;
	},
) {
	const sessionActs = useSessionActs();
	const activity = useOperatorActivity();
	const rows = inventory.references;
	const whole = rows.length === inventory.totals.references;
	/** The kind whose rows were last asked for, which is the one that waits. */
	const [asked, setAsked] = useState<OperatorReferenceKind | null>(null);
	const narrowing = choice.narrowing("references");
	return (
		<OperatorInventory
			id="operatorReferences"
			category="references"
			words={WORDS}
			state={inventory}
			acts={acts}
			scopeReady={scopeReady}
			choose={{ category: "references", words: referencesRetiring, choice }}
		>
			{OPERATOR_REFERENCE_KINDS.map((kind) => {
				const label = referenceKindLabels[kind];
				const held = rows.filter((row) => row.kind === kind);
				if (held.length === 0) return null;
				return (
					<div className="ops-kind-group" key={kind} data-kind={kind}>
						<p className="ops-kind-head">
							<Button
								variant="link"
								busy={narrowing && asked === kind}
								disabled={activity.sweeping}
								title={referencesShowOnly(label)}
								onClick={() => {
									setAsked(kind);
									choice.narrow("references", onlyReferenceKind(kind));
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
										<OperatorRowHead
											tick={choice.tick("references", row, name)}
											name={name}
											act={!row.you && acts.asker(
												key,
												referenceReleaseAsk,
												askingAbout(referenceReleaseAsk, name),
											)}
										>
											{row.room !== "" && row.member !== "" && (
												<span className="entry-meta">
													{operatorReferenceMember(row.member)}
												</span>
											)}
											{row.you && <span className="tag" data-tone="quiet">{operatorYours}</span>}
										</OperatorRowHead>
										<p className="hint">{row.detail}</p>
										{acts.confirm(key, {
											say: referenceReleaseEffect,
											label: referenceRelease,
											request: () => sessionActs.releaseOperatorReference(row.id),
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
