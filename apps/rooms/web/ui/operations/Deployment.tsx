// The deployment page: what the host is set up to run, how far the running
// rooms and bots have come from it, and the repairs an operator can approve.
//
// The host's controller publishes a report and this page reads it. Nothing
// here changes the deployment. An approval names one offer in one report, and
// the controller answers it in a later one. A diagnostics link reads the same
// page with nothing to approve.
import { useEffect, useRef } from "react";
import { type DeploymentFailure, useSessionActs } from "../session/acts.ts";
import { deployment as copy } from "../../../lib/text/deployment.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { CopyError } from "../controls/Copy.tsx";
import { Said } from "../controls/Said.tsx";
import { dayLabel, fmtTime } from "../content/text.ts";
import { dayToday } from "../../../lib/text/directory.ts";
import { LoadingSurface } from "../controls/Loading.tsx";
import { OpsSubpageHead } from "./Subpage.tsx";
import { DEPLOYMENT_PAGE, paneForCap } from "../state/operations/panes.ts";
import { Change } from "./deployment/Change.tsx";
import { Held } from "./deployment/Held.tsx";
import { Plan } from "./deployment/Plan.tsx";
import { Saved } from "./deployment/Saved.tsx";
import { Entry, Fold, Reason, Settings, StateTag } from "./deployment/parts.tsx";
import { Section } from "./Section.tsx";
import { StandingTag } from "./deployment/Standing.tsx";
import { advance, failed, fresh, placeOf, reviewClosed } from "./deployment/interaction.ts";
import { useInteraction } from "./deployment/asked.ts";
import { branches, resource, type Row, stops, told, work } from "./deployment/tree.ts";
import { useDeploymentReport } from "./deployment/watch.ts";

const READ_MS = 3000;

function checked(at: number): string {
	const time = fmtTime(new Date(at));
	const day = dayLabel(at);
	return copy.checked(day === dayToday ? time : copy.on(day, time));
}

export function Deployment({ link, selection }: {
	/** The directory link the report is read through. */
	link: string | null;
	/** The operator link that acts here, or null for a reader who only looks. */
	selection: string | null;
}) {
	const acts = useSessionActs();
	const watch = useDeploymentReport(link, READ_MS);
	const { report, lost, stale } = watch;
	const { interaction, setInteraction, sayAway } = useInteraction(selection);
	const pending = interaction != null && "request" in interaction ? interaction : undefined;
	const review = interaction != null && "review" in interaction ? interaction.review : undefined;
	const ended = interaction != null && "said" in interaction ? interaction : undefined;
	const target = report?.target;
	const groups = target ? branches(target, report.conditions) : [];
	const approved = report?.active;
	const plan = work(groups);
	const place = placeOf(interaction, approved, plan.changes);
	const answers = useRef<HTMLDivElement>(null);
	const placed = `${approved ? "approved" : "changes"} ${place}`;
	// The focus goes to an answer only from what it replaced: the question, the
	// Withdraw press, or the answer's own last place. A reader who has gone on to
	// something else keeps their place, and the page never scrolls for an answer
	// that was already given.
	const was = useRef({ interaction, placed, focused: false, seen: false });
	useEffect(() => {
		const { interaction: before, placed: from, focused, seen } = was.current;
		was.current.interaction = interaction;
		was.current.placed = placed;
		const lost = document.activeElement === document.body;
		const closed = before != null && "review" in before && interaction != null && !review;
		const withdrew = before !== interaction && pending?.withdrawing && !pending.notice;
		if ((closed && lost) || withdrew) answers.current?.focus();
		else if (from !== placed && focused && lost) {
			answers.current?.focus({ preventScroll: !seen || (ended != null && before === interaction) });
		}
	}, [interaction, pending, review, ended, placed]);
	useEffect(() => {
		if (!answers.current) return;
		const watch = new IntersectionObserver(([entry]) => {
			was.current.seen = entry.isIntersecting;
		});
		watch.observe(answers.current);
		return () => watch.disconnect();
	}, [placed]);
	const enabled = !stale && !pending;
	async function request(node?: string) {
		if (!report || selection === null) return;
		const approval = node ? { request: report.revision, node } : report.active;
		if (!approval) return;
		if (
			node &&
			(review?.node !== node || review.request !== report.revision || !enabled || !fresh(report, Date.now()) ||
				!report.offers[node])
		) {
			setInteraction(reviewClosed(node, stale));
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
			const moved = await acts.runOperatorInventoryAction(selection, async () => {
				failure = await acts.requestDeployment(input);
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
		const name = resource(approval.node, report.target, report.conditions);
		sayAway(pressRefused(node ? copy.approve : copy.withdraw, refusal.why, name));
	}
	useEffect(() => {
		setInteraction((current) => advance(current, report, stale));
	}, [setInteraction, report, stale]);

	/** The button that opens the review of one offer, gone while it is open, and
	 * the review itself. */
	function repair(node: string, title: string, rows: readonly Row[]) {
		if (selection === null || !report?.offers[node]) return null;
		const action = rows.length > 1 ? copy.reviewAll(rows.length) : copy.review;
		const label = copy.reviewFor(action, title);
		const asking = review?.request === report.revision && review.node === node;
		// A note every row shares is said once, under them all.
		const note = rows.every((row) => row.detail === rows[0].detail) ? rows[0].detail : undefined;
		const saved = rows.some((row) => row.cells ?? row.facts);
		const settings = (row: Row) => <Settings row={{ cells: row.cells, facts: row.facts }} />;
		return {
			asker: (
				<>
					{!asking && (
						<Button
							id={`deploymentReview-${node}`}
							variant="quiet"
							disabled={!enabled}
							busy={!stale && pending?.node === node && !pending.notice}
							aria-label={label}
							onClick={() => setInteraction({ review: { request: report.revision, node } })}
						>
							{action}
						</Button>
					)}
				</>
			),
			question: asking && (
				<Confirm
					key={node}
					label={label}
					say={copy.confirm(
						rows.length > 1
							? copy.theseChanges(rows.length)
							: /^(seat|control|operation|session)\//.test(node)
							? copy.thisChange
							: copy.changesTo(title),
					)}
					keep={copy.cancel}
					commit={copy.approve}
					tone="primary"
					commitDisabled={!enabled}
					onKeep={() => setInteraction(null)}
					onCommit={() => void request(node)}
				>
					{rows.length > 1 && (
						<ul className="entries deployment-work">
							{rows.map((row) => (
								<Entry key={row.key} row={row} tag={false}>
									<Reason row={row} />
									{!note && row.detail && <p className="entry-meta">{row.detail}</p>}
								</Entry>
							))}
						</ul>
					)}
					{note && <p>{note}</p>}
					{(node === "bots" || node.startsWith("bot/")) && <p>{copy.botScope(rows.length)}</p>}
					{saved && (
						<Fold className="deployment-settings" summary={copy.settings}>
							{() =>
								rows.length > 1
									? (
										<ul className="entries deployment-work">
											{rows.map((row) => (
												<Entry key={row.key} row={row} tag={false}>{settings(row)}</Entry>
											))}
										</ul>
									)
									: settings(rows[0])}
						</Fold>
					)}
				</Confirm>
			),
		};
	}

	const waiting = pending && !pending.notice && !stale && (pending.withdrawing || !report?.active)
		? pending.withdrawing ? copy.withdrawing : copy.waiting
		: "";
	const answer = (key: string) =>
		key === place && (
			<div
				className="deployment-answers"
				ref={answers}
				tabIndex={-1}
				onFocus={() => was.current.focused = true}
				onBlur={() => was.current.focused = false}
			>
				{pending?.notice && <Said kind="failure">{pending.notice}</Said>}
				{waiting !== "" && <p className="entry-meta" role="status">{waiting}</p>}
				{ended && (ended.kind
					? <Said kind={ended.kind}>{ended.said}</Said>
					: <p className="entry-meta" role="status">{ended.said}</p>)}
			</div>
		);
	const doing = approved
		? told([...plan.working, ...plan.changes.flatMap((group) => group.changes)], approved.node)
		: [];
	const own = doing.find((row) => row.key === approved?.node);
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
				{lost && (
					<p className="hint" id="deploymentLostWhy" role="alert">
						{lost} <CopyError text={lost} />
					</p>
				)}
				{report && stops(report).filter(({ said }) => said !== ended?.said).map(({ said, asked }) =>
					asked
						? <p key={said} className="entry-meta" role="status">{said}</p>
						: <Said key={said} kind="failure">{said}</Said>
				)}
				{answer("")}
			</OpsSubpageHead>
			<div className="deployment-body">
				{report === undefined && !lost && <LoadingSurface what={copy.report} layout="pane" />}
				{report === null && (
					<div className="group well">
						<p className="empty">{copy.empty}</p>
					</div>
				)}
				{approved && (
					<Section arrives id="deploymentApproved" title={copy.approved}>
						<div className="deployment-work">
							<div
								className="entry"
								onFocus={() => was.current.focused = true}
								onBlur={() => was.current.focused = false}
							>
								<div className="entry-head">
									<span
										className={groups.some(({ key }) => key === approved.node)
											? "group-label"
											: "entry-name"}
									>
										{resource(approved.node, report.target, report.conditions)}
										{own && <StateTag row={own} />}
									</span>
									{selection !== null && (
										<div className="actions">
											<Button
												variant="quiet"
												busy={!!pending?.withdrawing && !pending.notice}
												onClick={() => void request()}
											>
												{copy.withdraw}
											</Button>
										</div>
									)}
								</div>
								{own && <Reason row={own} />}
								{doing.length > (own ? 1 : 0) && (
									<ul className="entries deployment-work">
										{doing.filter((row) => row !== own).map((row) => (
											<Entry key={row.key} row={row}>
												<Reason row={row} />
											</Entry>
										))}
									</ul>
								)}
								<p className="hint guidance">{copy.stopping}</p>
								{answer(approved.node)}
							</div>
						</div>
					</Section>
				)}
				{target && (
					<>
						<Plan
							groups={groups}
							conditions={report.conditions}
							repair={repair}
							reviewing={review?.request === report.revision ? review.node : undefined}
							approved={approved != null}
							acts={selection !== null}
							answer={answer}
						/>
						<Saved groups={groups} target={target} />
					</>
				)}
				{(report !== undefined || lost) && (
					<Held under={target != null}>{(held) => <Change held={held} />}</Held>
				)}
			</div>
		</div>
	);
}
