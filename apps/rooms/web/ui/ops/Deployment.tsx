// The deployment page: what the host is set up to run, how far the running
// rooms and bots have come from it, and the repairs an operator can approve.
//
// The host's controller publishes a report and this page reads it. Nothing
// here changes the deployment. An approval names one offer in one report, and
// the controller answers it in a later one.
import { useEffect, useRef } from "react";
import { type DeploymentFailure, useRoomsSession } from "../controller/session.ts";
import { deployment as copy } from "../../../lib/text/deployment.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { dayLabel, fmtTime } from "../text.ts";
import { dayToday } from "../../../lib/text/directory.ts";
import { OpsLoading } from "./Loading.tsx";
import { SectionTitle } from "./Section.tsx";
import { OpsSubpageHead } from "./Subpage.tsx";
import { DEPLOYMENT_PAGE, paneForCap } from "./panes.ts";
import { Plan, Reason, Settings } from "./deployment/Plan.tsx";
import { StandingTag } from "./deployment/Standing.tsx";
import { advance, failed, fresh, reviewClosed } from "./deployment/interaction.ts";
import { useInteraction } from "./deployment/asked.ts";
import { resource, type Row } from "./deployment/tree.ts";
import { useDeploymentReport } from "./deployment/watch.ts";

const READ_MS = 3000;

function checked(at: number): string {
	const time = fmtTime(new Date(at));
	const day = dayLabel(at);
	return copy.checked(day === dayToday ? time : copy.on(day, time));
}

export function Deployment({ selection }: { selection: string }) {
	const session = useRoomsSession();
	const watch = useDeploymentReport(selection, READ_MS);
	const { report, lost, stale } = watch;
	const { interaction, setInteraction, sayAway } = useInteraction(selection);
	const pending = interaction != null && "request" in interaction ? interaction : undefined;
	const review = interaction != null && "review" in interaction ? interaction.review : undefined;
	const ended = interaction != null && "said" in interaction ? interaction : undefined;
	const answers = useRef<HTMLDivElement>(null);
	const wasReviewing = useRef(false);
	useEffect(() => {
		if (!review && (pending || (wasReviewing.current && interaction))) answers.current?.focus();
		wasReviewing.current = !!review;
	}, [interaction, pending, review]);
	const enabled = !stale && !pending;
	async function request(node?: string) {
		if (!report) return;
		const approval = node ? { request: report.revision, node } : report.active;
		if (!approval) return;
		if (
			node &&
			(review?.node !== node || review.request !== report.revision || !enabled || !fresh(report, Date.now()) ||
				!report.offers[node])
		) {
			setInteraction(reviewClosed(stale));
			return;
		}
		const sent = node ? approval : { ...approval, withdrawing: true };
		setInteraction(sent);
		const input = JSON.stringify({
			revision: report.revision,
			work: node ? { action: "approve", node } : { action: "withdraw" },
		});
		let failure: DeploymentFailure | null = null;
		try {
			const moved = await session.runOperatorInventoryAction(selection, async () => {
				failure = await session.requestDeployment(input);
				return "";
			});
			// Another Operator link was chosen, so the request never left.
			if (moved) failure = { why: moved, unanswered: false };
		} catch {
			failure = { why: copy.unknown, unanswered: true };
		}
		const refusal: DeploymentFailure | null = failure;
		if (refusal == null) return;
		// The host's own answer can land first, and then this one says nothing.
		let answered = false;
		setInteraction((current) => {
			answered = current != null && current !== sent;
			return failed(current, sent, refusal);
		});
		if (answered) return;
		const about = resource(approval.node, report.target, report.conditions);
		sayAway(pressRefused(node ? copy.restore : copy.withdraw, refusal.why, about));
	}
	useEffect(() => {
		setInteraction((current) => advance(current, report, stale));
	}, [report, stale]);

	/** The button that opens the review of one offer, and the review itself. */
	function repair(node: string, title: string, rows: readonly Row[]) {
		if (!report?.offers[node]) return null;
		const action = rows.length > 1 ? copy.reviewAll(rows.length) : copy.review;
		const label = copy.reviewFor(action, title);
		const asking = review?.request === report.revision && review.node === node;
		return {
			asker: (
				<Button
					variant="quiet"
					disabled={!enabled || asking}
					aria-label={label}
					onClick={() => setInteraction({ review: { request: report.revision, node } })}
				>
					{action}
				</Button>
			),
			question: asking && (
				<Confirm
					key={node}
					label={label}
					say={copy.confirm(title)}
					keep={copy.cancel}
					commit={copy.restore}
					tone="primary"
					commitDisabled={!enabled}
					onKeep={() => setInteraction(null)}
					onCommit={() => void request(node)}
				>
					{rows.map((row) => (
						<div className="deployment-values" key={row.key}>
							{rows.length > 1 && <p className="group-label">{row.title}</p>}
							{rows.length > 1 && <Reason row={row} />}
							<Settings row={row} />
						</div>
					))}
					{(node === "bots" || node.startsWith("bot/")) && <p className="hint guidance">{copy.botScope}</p>}
				</Confirm>
			),
		};
	}

	const waiting = pending && !pending.notice && !stale && (pending.withdrawing || !report?.active)
		? pending.withdrawing ? copy.withdrawing : copy.waiting
		: "";
	return (
		<div className="ops-pane deployment">
			<OpsSubpageHead
				pane={paneForCap("operator")}
				page={DEPLOYMENT_PAGE}
				standing={<StandingTag watch={watch} />}
				aside={report && (
					<time className="entry-meta" dateTime={new Date(report.updated).toISOString()}>
						{checked(report.updated)}
					</time>
				)}
			>
				{report && !lost && <p className="lead" role="status">{stale ? copy.stale : report.summary}</p>}
				{lost && <Said kind="failure">{report === undefined ? copy.lostFirst : copy.lost}</Said>}
				{report?.conditions.deployment?.messages.map((said, at) => <Said key={at} kind="failure">{said}</Said>)}
				<div className="deployment-answers" ref={answers} tabIndex={-1}>
					{pending?.notice && <Said kind="failure">{pending.notice}</Said>}
					{waiting !== "" && <p className="lead" role="status">{waiting}</p>}
					{ended && (ended.kind
						? <Said kind={ended.kind}>{ended.said}</Said>
						: <p className="lead" role="status">{ended.said}</p>)}
				</div>
			</OpsSubpageHead>
			{report === undefined && !lost && <OpsLoading what={copy.report} />}
			{report === null && (
				<div className="group well">
					<p className="empty">{copy.empty}</p>
				</div>
			)}
			{report?.active && (
				<section className="ops-section" id="deploymentApproved">
					<SectionTitle>{copy.approved}</SectionTitle>
					<div className="group well">
						<div className="entry">
							<div className="entry-head" data-one-line>
								<span className="entry-name">
									{resource(report.active.node, report.target, report.conditions)}
								</span>
								<div className="actions">
									<Button
										variant="quiet"
										busy={!!pending?.withdrawing && !pending.notice}
										onClick={() => void request()}
									>
										{copy.withdraw}
									</Button>
								</div>
							</div>
							<p className="entry-meta">{copy.stopping}</p>
						</div>
					</div>
				</section>
			)}
			{report?.target && (
				<Plan
					target={report.target}
					conditions={report.conditions}
					repair={repair}
					reviewing={review?.request === report.revision ? review.node : undefined}
				/>
			)}
		</div>
	);
}
