// The report's own rows: what is under way, what needs someone, what an
// operator can review, and everything the host saved. Each is a list of
// entries, as every other operator inventory is.
import { Fragment, type ReactNode, useState } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { classNames } from "../../classes.ts";
import { SectionTitle } from "../Section.tsx";
import { branches, dependencies, type Row, work } from "./tree.ts";
import type { Conditions, Target } from "./report.ts";

const TONE: Partial<Record<Row["state"], string>> = {
	blocked: "danger",
	unknown: "danger",
	modified: "accent",
	waiting: "quiet",
	unchecked: "quiet",
};

/** What the host saved for one resource. */
export function Settings({ row }: { row: Row }) {
	return (
		<>
			{row.facts && (
				<dl className="dirfacts">
					{Object.entries(row.facts).map(([key, value]) => (
						<Fragment key={key}>
							<dt>{key}</dt>
							<dd>{value}</dd>
						</Fragment>
					))}
				</dl>
			)}
			{row.detail && <p className="entry-meta">{row.detail}</p>}
		</>
	);
}

/** Why a resource is not as saved. */
export function Reason({ row }: { row: Row }) {
	return (
		<>
			{row.messages.map((step, at) => <p className="entry-meta" key={at}>{step}</p>)}
			{row.needs.length > 0 && <p className="entry-meta">{copy.waitingOn(row.needs)}</p>}
		</>
	);
}

function Fold(
	{ className, summary, children }: { className?: string; summary: ReactNode; children: () => ReactNode },
) {
	// Drawn at the first opening and kept, so closing has something to fold.
	const [opened, setOpened] = useState(false);
	return (
		<details
			className={classNames("disclosure fold", className)}
			onToggle={(event) => event.currentTarget.open && setOpened(true)}
		>
			<summary>{summary}</summary>
			{opened && children()}
		</details>
	);
}

function Impact({ rows }: { rows: readonly Row[] }) {
	if (!rows.length) return null;
	return (
		<Fold className="deployment-impact" summary={copy.affected(rows.length)}>
			{() => <ul>{rows.map((row) => <li key={row.key}>{row.title}</li>)}</ul>}
		</Fold>
	);
}

/** One resource: its name, how it stands, what can be done, and the rest. */
function Entry({ row, tag = true, act, children }: {
	row: Row;
	/** Off where the section's own title already says how its rows stand. */
	tag?: boolean;
	act?: ReactNode;
	children?: ReactNode;
}) {
	return (
		<li className="entry" data-state={row.state}>
			<div className="entry-head" data-one-line={tag || undefined}>
				<span className="entry-name">{row.title}</span>
				{tag && <span className="tag" data-tone={TONE[row.state]}>{row.label}</span>}
				{act && <div className="actions">{act}</div>}
			</div>
			{children}
		</li>
	);
}

type Props = {
	reviewing: string | undefined;
	target: Target;
	conditions: Conditions;
	repair: (
		key: string,
		title: string,
		rows: readonly Row[],
	) => { asker: ReactNode; question: ReactNode } | null;
};

export function Plan({ target, conditions, repair, reviewing }: Props) {
	const groups = branches(target, conditions);
	const affected = dependencies(groups, conditions);
	const { working, problems, changes } = work(groups);
	return (
		<>
			{[
				{ id: "deploymentProblems", title: copy.attention, rows: problems },
				{ id: "deploymentWorking", title: copy.working, rows: working },
			].map(({ id, title, rows }) =>
				rows.length > 0 && (
					<section className="ops-section" id={id} key={id}>
						<SectionTitle count={rows.length}>{title}</SectionTitle>
						<div className="group well">
							<ul className="entries">
								{rows.map((row) => (
									<Entry key={row.key} row={row} tag={row.state !== "reconciling"}>
										<Reason row={row} />
										{row.state !== "reconciling" && row.manager && (
											<p className="entry-meta">{copy.savedManager(row.manager)}</p>
										)}
										<Impact rows={affected(row)} />
									</Entry>
								))}
							</ul>
						</div>
					</section>
				)
			)}
			{changes.length > 0 && (
				<section className="ops-section" id="deploymentChanges">
					<SectionTitle count={changes.reduce((sum, group) => sum + group.changes.length, 0)}>
						{copy.changes}
					</SectionTitle>
					<div className="group well">
						{changes.map((group) => {
							const all = group.changes.length > 1 ? repair(group.key, group.title, group.changes) : null;
							return (
								<div className="ops-kind-group" key={group.key}>
									<div className="entry-head">
										<h4 className="group-label">{group.title}</h4>
										{all && <div className="actions">{all.asker}</div>}
									</div>
									{all?.question}
									{reviewing !== group.key && (
										<ul className="entries">
											{group.changes.map((row) => {
												const stop = row.key.startsWith("stop/");
												const one = stop ? null : repair(row.key, row.title, [row]);
												return (
													<Entry key={row.key} row={row} tag={false} act={one?.asker}>
														<Reason row={row} />
														{stop && <p className="entry-meta">{copy.host}</p>}
														<Impact rows={affected(row)} />
														{one?.question}
													</Entry>
												);
											})}
										</ul>
									)}
								</div>
							);
						})}
					</div>
				</section>
			)}
			<section className="ops-section" id="deploymentSaved">
				<SectionTitle>{copy.saved}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{copy.edit}</p>
					<div className="deployment-index">
						{groups.map((group) => (
							<Fold
								key={group.key}
								className="deployment-group"
								summary={
									<>
										<span className="entry-name">{group.title}</span>
										<span className="entry-meta">{group.summary}</span>
									</>
								}
							>
								{() => (
									<ul className="entries">
										{group.rows.map((row) => (
											<Entry key={row.key} row={row}>
												<Settings row={row} />
												<Reason row={row} />
											</Entry>
										))}
									</ul>
								)}
							</Fold>
						))}
						<Fold className="deployment-group" summary={<span className="entry-name">{copy.source}</span>}>
							{() => <pre className="deployment-source">{JSON.stringify(target, null, 2)}</pre>}
						</Fold>
					</div>
				</div>
			</section>
		</>
	);
}
