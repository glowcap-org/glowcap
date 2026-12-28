// What the report asks of someone: problems to look into, and the changes an
// operator can review.
import type { ReactNode } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { ToPlan } from "./Change.tsx";
import { Entry, Fold, Reason } from "./parts.tsx";
import { Section } from "../Section.tsx";
import { type Branch, dependencies, type Row, work } from "./tree.ts";
import type { Conditions } from "./report.ts";

/** Stopping a bot is the host's own act, so no operator is offered it. */
const hostOnly = (row: Row) => row.key.startsWith("stop/");
/** A stop or removal in trouble names the host itself, the only one who can act. */
const hostNamed = (row: Row) => hostOnly(row) || row.key.startsWith("remove/");

function Impact({ rows }: { rows: readonly Row[] }) {
	if (!rows.length) return null;
	return (
		<Fold className="deployment-impact" summary={copy.affected(rows.length)}>
			{() => <ul>{rows.map((row) => <li key={row.key}>{row.title}</li>)}</ul>}
		</Fold>
	);
}

type Props = {
	groups: Branch[];
	conditions: Conditions;
	reviewing: string | undefined;
	/** The approved repair tells its own work. Its report looks at nothing else
	 * and offers nothing, so there is no change to review until it ends. */
	approved: boolean;
	/** Whether this reader can approve a change. */
	acts: boolean;
	/** What was said about a change, drawn beside it. */
	answer: (key: string) => ReactNode;
	repair: (
		key: string,
		title: string,
		rows: readonly Row[],
	) => { asker: ReactNode; question: ReactNode } | null;
};

export function Plan({ groups, conditions, repair, reviewing, approved, acts, answer }: Props) {
	const affected = dependencies(groups, conditions);
	const { problems, changes, toReview } = work(groups);
	return (
		<>
			{problems.length > 0 && (
				<Section arrives id="deploymentProblems" title={copy.attention} count={problems.length}>
					{!acts && !problems.every(hostNamed) && <p className="hint guidance">{copy.lookOnlyProblems}</p>}
					<ul className="entries deployment-work">
						{problems.map((row) => (
							<Entry key={row.key} row={row}>
								<Reason row={row} />
								{row.manager && <p className="entry-meta">{copy.savedManager(row.manager)}</p>}
								<Impact rows={affected(row)} />
							</Entry>
						))}
					</ul>
				</Section>
			)}
			{!approved && changes.length > 0 && (
				<Section arrives id="deploymentChanges" title={copy.changes} count={toReview}>
					{!acts && changes.some((group) =>
						!group.changes.every(hostOnly)
					) && <p className="hint guidance">{copy.lookOnly}</p>}
					{changes.map((group) => {
						const all = group.changes.length > 1 ? repair(group.key, group.title, group.changes) : null;
						return (
							<div className="ops-kind-group" key={group.key}>
								<div className="entry-head">
									<h4 className="group-label">{group.title}</h4>
									{all && <div className="actions">{all.asker}</div>}
								</div>
								{all?.question}
								{answer(group.key)}
								{reviewing !== group.key && (
									<ul className="entries deployment-work">
										{group.changes.map((row) => {
											const stop = hostOnly(row);
											const one = stop ? null : repair(row.key, row.title, [row]);
											return (
												<Entry key={row.key} row={row} tag={false} act={one?.asker}>
													<Reason row={row} />
													{stop && (
														<p className="entry-meta">
															{copy.host} <ToPlan />
														</p>
													)}
													<Impact rows={affected(row)} />
													{one?.question}
													{answer(row.key)}
												</Entry>
											);
										})}
									</ul>
								)}
							</div>
						);
					})}
				</Section>
			)}
		</>
	);
}
