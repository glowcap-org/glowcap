// Everything the host saved: a row for each room and bot, which opens on its
// settings, and the file itself at the foot.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { ToPlan } from "./Change.tsx";
import { inventory, type Subject } from "./inventory.ts";
import { Entry, Fold, Reason, Settings, StateTag } from "./parts.tsx";
import { Section } from "../Section.tsx";
import type { Branch } from "./tree.ts";
import type { Target } from "./report.ts";

function Head({ row, standing, quiet }: Subject & { quiet: boolean }) {
	// A room or bot that is as saved needs no mark. One kept offline or removed
	// says so, because its neighbors run.
	const settled = standing.state === "reconciled";
	const running = standing.label === copy.states.reconciled;
	const marked = !(settled && running) && !(quiet && standing.state === "unchecked");
	return (
		<span className="deployment-subject">
			<span className="entry-head">
				<span className="entry-name">{row.title}</span>
				{row.kind && <span className="tag deployment-kind" data-tone="quiet">{row.kind}</span>}
				{marked && <StateTag row={standing} {...(settled && { tone: "quiet" })} />}
			</span>
			{row.line && <span className="entry-meta" data-told={row.cells ? "" : undefined}>{row.line}</span>}
			{/* The line already says these to a reader who hears the page. */}
			{Object.entries(row.cells ?? {}).map(([name, value]) => (
				<span
					key={name}
					className="deployment-cell"
					data-none={value === copy.noProject || undefined}
					aria-hidden="true"
				>
					{value}
				</span>
			))}
		</span>
	);
}

/** The names of the columns, where the page is wide enough to draw them. */
function Columns({ subjects }: { subjects: readonly Subject[] }) {
	const cells = subjects.find(({ row }) => row.cells)?.row.cells;
	return cells && (
		<div className="deployment-subject deployment-columns" aria-hidden="true">
			{["", ...Object.keys(cells)].map((name) => <span key={name}>{name}</span>)}
		</div>
	);
}

function SubjectRow({ subject, quiet, detail }: { subject: Subject; quiet: boolean; detail: boolean }) {
	const { row, parts } = subject;
	return (
		<li className="entry" data-state={subject.standing.state}>
			<Fold className="deployment-row" summary={<Head {...subject} quiet={quiet} />}>
				{() => (
					<div className="deployment-values">
						<Reason row={row} />
						<Settings row={{ facts: row.facts, detail: detail ? row.detail : undefined }} />
						{row.state === "removal" && (
							<p className="entry-meta">
								<ToPlan />
							</p>
						)}
						{parts.length > 0 && (
							<ul className="entries">
								{parts.map((part) => (
									<Entry key={part.key} row={part}>
										<Reason row={part} />
									</Entry>
								))}
							</ul>
						)}
					</div>
				)}
			</Fold>
		</li>
	);
}

export function Saved({ groups, target }: { groups: readonly Branch[]; target: Target }) {
	return (
		<>
			{inventory(groups).map(({ key, title, subjects, asSaved, unchecked, quiet }) => (
				<Section
					arrives
					key={key}
					id={`deployment-${key}`}
					title={title}
					count={key === "shared" ? undefined : subjects.length}
					aside={asSaved === undefined
						? unchecked > 0 ? copy.unlooked(unchecked, subjects.length) : undefined
						: copy.asSaved(asSaved, subjects.length)}
				>
					{key === "rooms" && <p className="hint guidance">{copy.membershipScope}</p>}
					<Columns subjects={subjects} />
					<ul className="entries deployment-subjects">
						{subjects.map((subject) => (
							<SubjectRow
								key={subject.row.key}
								subject={subject}
								quiet={quiet}
								detail={key !== "rooms"}
							/>
						))}
					</ul>
				</Section>
			))}
			<Section arrives id="deploymentSaved" title={copy.saved}>
				<Fold className="deployment-row" summary={<span className="entry-name">{copy.source}</span>}>
					{() => (
						<pre
							className="deployment-source"
							role="region"
							aria-label={copy.saved}
							tabIndex={0}
						>{JSON.stringify(target, null, 2)}</pre>
					)}
				</Fold>
			</Section>
		</>
	);
}
