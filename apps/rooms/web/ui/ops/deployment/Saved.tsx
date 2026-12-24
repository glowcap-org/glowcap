// Everything the host saved: a row for each room and bot, which opens on its
// settings, and the file itself at the foot.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { classNames } from "../../classes.ts";
import { inventory, type Subject } from "./inventory.ts";
import { Entry, Fold, Reason, Section, Settings, StateTag } from "./parts.tsx";
import type { Branch } from "./tree.ts";
import type { Target } from "./report.ts";

function Head({ row, standing }: Subject) {
	// A room or bot that is as saved needs no mark. One kept offline or removed
	// says so, because its neighbors run.
	const settled = standing.state === "reconciled";
	const running = standing.label === copy.states.reconciled;
	return (
		<span className="deployment-subject">
			<span className="entry-head">
				<span className="entry-name">{row.title}</span>
				{row.kind && <span className="tag" data-tone="quiet">{row.kind}</span>}
				{!(settled && running) && <StateTag row={standing} {...(settled && { tone: "quiet" })} />}
			</span>
			{row.line && <span className="entry-meta">{row.line}</span>}
		</span>
	);
}

function SubjectRow({ subject, detail }: { subject: Subject; detail: boolean }) {
	const { row, parts } = subject;
	return (
		<li className="entry" data-state={subject.standing.state}>
			<Fold className="deployment-row" summary={<Head {...subject} />}>
				{() => (
					<div className="deployment-values">
						<Reason row={row} />
						<Settings row={detail ? row : { facts: row.facts }} />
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
			{inventory(groups).map(({ key, title, subjects, asSaved }) => (
				<Section
					key={key}
					id={`deployment-${key}`}
					title={title}
					count={key === "shared" ? undefined : subjects.length}
					aside={asSaved === undefined ? undefined : copy.asSaved(asSaved, subjects.length)}
				>
					{key === "rooms" && <p className="hint guidance">{copy.membershipScope}</p>}
					<ul className={classNames("entries deployment-subjects", subjects.length > 1 && "ops-two-up")}>
						{subjects.map((subject) => (
							<SubjectRow key={subject.row.key} subject={subject} detail={key !== "rooms"} />
						))}
					</ul>
				</Section>
			))}
			<Section id="deploymentSaved" title={copy.saved}>
				<p className="hint guidance">{copy.edit}</p>
				<Fold className="deployment-row" summary={<span className="entry-name">{copy.source}</span>}>
					{() => <pre className="deployment-source">{JSON.stringify(target, null, 2)}</pre>}
				</Fold>
			</Section>
		</>
	);
}
