// What every row on the deployment page is drawn from: a section, an entry in
// it, why the entry is not as saved, what the host saved for it, and a fold.
import { Fragment, type ReactNode, useState } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { classNames } from "../../classes.ts";
import { SectionTitle } from "../Section.tsx";
import type { Row } from "./tree.ts";

const TONE: Partial<Record<Row["state"], string>> = {
	blocked: "danger",
	unknown: "danger",
	removal: "warn",
	modified: "accent",
	waiting: "quiet",
	unchecked: "quiet",
};

export function Section({ id, title, count, aside, children }: {
	id: string;
	title: string;
	count?: number;
	/** A short fact about every row, at the title's end. */
	aside?: string;
	children: ReactNode;
}) {
	return (
		<section className="ops-section" id={id} data-arrival="fade">
			<div className="deployment-title">
				<SectionTitle count={count}>{title}</SectionTitle>
				{aside && <span className="entry-meta">{aside}</span>}
			</div>
			<div className="group well">{children}</div>
		</section>
	);
}

export function StateTag({ row, tone = TONE[row.state] }: { row: Pick<Row, "state" | "label">; tone?: string }) {
	return <span className="tag" data-tone={tone}>{row.label}</span>;
}

/** One resource: its name, how it stands, what can be done, and the rest. */
export function Entry({ row, tag = true, act, children }: {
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
				{tag && <StateTag row={row} />}
				{act && <div className="actions">{act}</div>}
			</div>
			{children}
		</li>
	);
}

/** Why a resource is not as saved: the steps that would restore it, or what
 * stopped them, and what it waits on. */
export function Reason({ row }: { row: Row }) {
	const lines = row.needs.length > 0 ? [...row.messages, copy.waitingOn(row.needs)] : row.messages;
	if (lines.length === 0) return null;
	return (
		<ul className="deployment-steps entry-meta">
			{lines.map((line, at) => <li key={at}>{line}</li>)}
		</ul>
	);
}

/** What the host saved for one resource. */
export function Settings({ row, wide }: {
	row: Pick<Row, "facts" | "detail">;
	/** Pairs share a line where the column has room for two. */
	wide?: boolean;
}) {
	return (
		<>
			{row.facts && (
				<dl className={classNames("dirfacts", wide && "deployment-wide")}>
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

export function Fold(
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
