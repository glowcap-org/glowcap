// How the deployment stands, in a tag. The door on the Operator page and the
// page's own head say it the same way.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { branches, work } from "./tree.ts";
import { type ReportWatch, useDeploymentReport } from "./watch.ts";

/** The door's reading only has to be recent, and it stands on a page opened
 * for something else. */
const DOOR_READ_MS = 30_000;

type Tone = "quiet" | "accent" | "warn" | "danger";

/** Null while there is nothing to say yet. */
export function standing({ report, lost, stale }: ReportWatch): { said: string; tone?: Tone } | null {
	if (report === null) return lost ? null : { said: copy.notSetUp, tone: "quiet" };
	if (report === undefined) return null;
	if (stale) return { said: copy.notUpdating, tone: "warn" };
	if (report.active) return { said: copy.repairing };
	if (report.target === null) return null;
	const { working, problems, toReview } = work(branches(report.target, report.conditions));
	const count = problems.length + (report.conditions.deployment?.messages.length ? 1 : 0);
	if (count > 0) return { said: copy.problems(count), tone: "danger" };
	if (toReview > 0) {
		return { said: copy.toReview(toReview), tone: "accent" };
	}
	if (
		Object.entries(report.conditions).some(([key, row]) =>
			key.startsWith("remove/") && (row.status === "pending" || row.managed && row.status === "current")
		)
	) {
		return { said: copy.hostRemoval, tone: "warn" };
	}
	if (working.length > 0) return { said: copy.states.reconciling };
	// The host's own rule for a deployment with nothing left to do.
	const settled = Object.values(report.conditions).every((row) => row.status === "current");
	return settled ? { said: copy.states.reconciled } : { said: copy.states.unchecked, tone: "quiet" };
}

export function StandingTag({ watch }: { watch: ReportWatch }) {
	const now = standing(watch);
	return now && <span className="tag" data-tone={now.tone}>{now.said}</span>;
}

export function DeploymentStanding({ selection }: { selection: string }) {
	return <StandingTag watch={useDeploymentReport(selection, DOOR_READ_MS)} />;
}
