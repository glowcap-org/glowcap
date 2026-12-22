import { Fragment, type ReactNode, useState } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { SectionTitle } from "../Section.tsx";
import { branches, dependencies, type Row } from "./tree.ts";
import type { Conditions, Target } from "./report.ts";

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
			{row.detail && <p>{row.detail}</p>}
		</>
	);
}

function State({ row }: { row: Row }) {
	return <span className="entry-meta" data-state={row.state}>{copy.states[row.state]}</span>;
}

function Reason({ row }: { row: Row }) {
	return (
		<>
			{row.messages.map((step, i) => <p key={i}>{step}</p>)}
			{row.needs.length > 0 && <p>{copy.waitingOn(row.needs)}</p>}
		</>
	);
}

function Disclosure(
	{ className, summary, children }: { className?: string; summary: ReactNode; children: () => ReactNode },
) {
	const [open, setOpen] = useState(false);
	return (
		<details className={className} onToggle={(event) => setOpen(event.currentTarget.open)}>
			<summary>{summary}</summary>
			{open && children()}
		</details>
	);
}

function Impact({ rows }: { rows: Row[] }) {
	if (!rows.length) return null;
	return (
		<Disclosure className="deployment-impact" summary={copy.affected(rows.length)}>
			{() => <ul>{rows.map((row) => <li key={row.key}>{row.title}</li>)}</ul>}
		</Disclosure>
	);
}

type Props = {
	reviewing: string | undefined;
	target: Target;
	conditions: Conditions;
	repair: (key: string, title: string, rows: Row[]) => ReactNode;
};

export function Plan({ target, conditions, repair, reviewing }: Props) {
	const groups = branches(target, conditions);
	const affected = dependencies(groups, conditions);
	const rows = groups.flatMap((group) => group.rows);
	const issues = rows.filter((row) =>
		row.state === "unknown" ||
		(row.state === "blocked" && (!row.needs.length || row.messages.length))
	);
	const working = rows.filter((row) => row.state === "reconciling");
	const changes = groups.filter((group) => group.changes.length);
	return (
		<div className="deployment-plan">
			{(issues.length > 0 || working.length > 0 || changes.length > 0) && (
				<div className="deployment-work">
					{[{ title: copy.working, items: working }, { title: copy.attention, items: issues }].map((
						{ title, items },
					) => items.length > 0 &&
						(
							<section className="ops-section" key={title}>
								<SectionTitle>{title}</SectionTitle>
								{items.map((row) => (
									<div key={row.key} className="well deployment-task" data-state={row.state}>
										<div className="deployment-line">
											<strong>{row.title}</strong>
											<State row={row} />
										</div>
										<Reason row={row} />
										{row.state !== "reconciling" && row.manager &&
											<p>{copy.savedManager(row.manager)}</p>}
										<Impact rows={affected(row)} />
									</div>
								))}
							</section>
						)
					)}
					{changes.length > 0 && (
						<section className="ops-section">
							<SectionTitle>{copy.changes}</SectionTitle>
							{changes.map((group) => (
								<div className="well deployment-task" key={group.key}>
									<strong>{group.title}</strong>
									{group.changes.length > 1 && repair(group.key, group.title, group.changes)}
									{reviewing !== group.key &&
										group.changes.map((row) => (
											<div className="deployment-change" key={row.key}>
												<strong>{row.title}</strong>
												<Reason row={row} />
												<Impact rows={affected(row)} />
												{row.key.startsWith("stop/")
													? <p>{copy.host}</p>
													: repair(row.key, row.title, [row])}
											</div>
										))}
								</div>
							))}
						</section>
					)}
				</div>
			)}
			<section className="ops-section deployment-saved">
				<SectionTitle>{copy.saved}</SectionTitle>
				<div className="well deployment-index">
					{groups.map((group) => (
						<Disclosure
							key={group.key}
							summary={
								<>
									<strong>{group.title}{group.key === "shared" && ` (${target.owner})`}</strong>
									<span className="entry-meta">
										{group.key === "stopped"
											? copy.stoppedCount(group.rows.length)
											: group.rows.length === 1
											? copy.states[group.rows[0].state]
											: copy.ready(group.current, group.rows.length)}
									</span>
								</>
							}
						>
							{() =>
								group.rows.map((row) => (
									<div key={row.key} className="deployment-setting">
										<div className="deployment-line">
											<strong>{row.title}</strong>
											<State row={row} />
										</div>
										<Settings row={row} />
										<Reason row={row} />
									</div>
								))}
						</Disclosure>
					))}
				</div>
				<p className="hint">{copy.edit}</p>
				<Disclosure className="deployment-source" summary={copy.source}>
					{() => <pre>{JSON.stringify(target, null, 2)}</pre>}
				</Disclosure>
			</section>
		</div>
	);
}
