import { deployment as copy } from "../../../lib/text/deployment.ts";
import { useEffect, useRef, useState } from "react";
import { Link } from "react-router";
import { useRoomsSession } from "../controller/session.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { useSayLate } from "../late_refusal.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { Plan, Settings } from "./deployment/Plan.tsx";
import {
	advance,
	fresh,
	type Interaction,
	reportLifetime,
	reviewClosed,
	unanswered,
} from "./deployment/interaction.ts";
import { parseReport, type Report } from "./deployment/report.ts";
import { resource, type Row } from "./deployment/tree.ts";

export function Deployment({ selection }: { selection: string }) {
	const session = useRoomsSession();
	const [report, setReport] = useState<Report | null>();
	const [lost, setLost] = useState(false);
	const sayLate = useSayLate();
	const [interaction, setInteraction] = useState<Interaction>(null);
	const pending = interaction != null && "request" in interaction ? interaction : undefined;
	const review = interaction != null && "review" in interaction ? interaction.review : undefined;
	const ended = interaction != null && "said" in interaction ? interaction : undefined;
	const status = useRef<HTMLElement>(null);
	const confirmation = useRef<HTMLDivElement>(null);
	const wasReviewing = useRef(false);
	const returnTo = useRef<string | null>(null);
	useEffect(() => {
		if (review) confirmation.current?.focus();
		else if (pending || (wasReviewing.current && interaction)) status.current?.focus();
		wasReviewing.current = !!review;
	}, [interaction, pending, review]);
	const [clock, setClock] = useState(Date.now);
	useEffect(() => {
		let done = false;
		let timer: ReturnType<typeof setTimeout> | undefined;
		async function poll() {
			try {
				if (!document.hidden) {
					const next = parseReport(await session.deploymentSnapshot());
					if (next === undefined) {
						if (!done) setLost(true);
						return;
					}
					if (done) return;
					setReport(next);
					setLost(false);
				}
			} catch {
				if (!done) setLost(true);
			} finally {
				if (!done) {
					setClock(Date.now());
					timer = setTimeout(poll, 3000);
				}
			}
		}
		void poll();
		return () => {
			done = true;
			clearTimeout(timer);
		};
	}, [session, selection]);
	useEffect(() => {
		if (!report) return;
		const expire = () => setClock(Date.now());
		const timer = setTimeout(
			expire,
			Math.max(0, Math.min(reportLifetime, report.updated + reportLifetime - Date.now())),
		);
		document.addEventListener("visibilitychange", expire);
		return () => {
			clearTimeout(timer);
			document.removeEventListener("visibilitychange", expire);
		};
	}, [report?.updated]);
	const stale = lost || !report || !fresh(report, clock);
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
		// The request was sent and the directory did not say it arrived.
		let notice = "";
		// The request never left, because another Operator link was chosen.
		let moved = "";
		try {
			moved = await session.runOperatorInventoryAction(selection, async () => {
				notice = await session.requestDeployment(input);
				return "";
			});
		} catch {
			notice = copy.unknown;
		}
		// A receipt or a withdrawal can arrive before the original call returns.
		if (notice) setInteraction((current) => unanswered(current, sent, notice));
		else if (moved) setInteraction((current) => current === sent ? { said: moved, kind: "failure" } : current);
		const about = resource(approval.node, report.target, report.conditions);
		sayLate(notice || moved, (why) => pressRefused(node ? copy.restore : copy.withdraw, why, about));
	}
	useEffect(() => {
		setInteraction((current) => advance(current, report, stale));
	}, [report, stale]);
	function repair(node: string, title: string, rows: Row[]) {
		if (!report?.offers[node]) return null;
		const group = rows.length > 1;
		const action = group ? copy.reviewAll(rows.length) : copy.review;
		if (review?.request !== report.revision || review.node !== node) {
			return (
				<Button
					variant="quiet"
					disabled={!enabled || !!review}
					ref={(button) => {
						if (button && returnTo.current === node) {
							returnTo.current = null;
							button.focus();
						}
					}}
					aria-label={copy.reviewFor(action, title)}
					onClick={() => setInteraction({ review: { request: report.revision, node } })}
				>
					{action}
				</Button>
			);
		}
		return (
			<div
				className="deployment-review"
				role="group"
				aria-label={copy.reviewFor(action, title)}
				ref={confirmation}
				tabIndex={-1}
			>
				<strong>{copy.savedValues}</strong>
				{rows.map((row) => (
					<div key={row.key}>
						{group && <strong>{row.title}</strong>}
						<Settings row={row} />
						{group && row.messages.map((step, i) => <p key={i}>{step}</p>)}
					</div>
				))}
				{(node === "bots" || node.startsWith("bot/")) && <p>{copy.botScope}</p>}
				<p>{copy.confirm(title)}</p>
				<div className="actions">
					<Button disabled={!enabled} onClick={() => void request(node)}>{copy.restore}</Button>
					<Button
						variant="quiet"
						onClick={() => {
							returnTo.current = node;
							setInteraction(null);
						}}
					>
						{copy.cancel}
					</Button>
				</div>
			</div>
		);
	}
	return (
		<div className="ops-pane deployment">
			<div className="deployment-head">
				<Link to={{ hash: "" }}>{copy.directory}</Link>
				<h2>{copy.title}</h2>
				{report && (
					<time className="entry-meta" dateTime={new Date(report.updated).toISOString()}>
						{copy.updated} {new Date(report.updated).toLocaleString()}
					</time>
				)}
			</div>
			<section className="ops-section deployment-status" ref={status} tabIndex={-1}>
				{lost
					? (
						<Said kind="failure">
							{report === undefined ? copy.lostFirst : copy.lost}
						</Said>
					)
					: report === undefined
					? <p role="status">{copy.loading}</p>
					: report === null
					? (
						<p>
							{copy.empty}
						</p>
					)
					: null}
				{report && (
					<>
						{!lost && <p role="status">{stale ? copy.stale : report.summary}</p>}
						{report.active && (
							<>
								<p>{copy.stopping(resource(report.active.node, report.target, report.conditions))}</p>
								<Button
									variant="quiet"
									disabled={!!pending?.withdrawing && !pending.notice}
									onClick={() => void request()}
								>
									{copy.withdraw}
								</Button>
							</>
						)}
						{report.conditions.deployment?.messages.map((m, i) => <Said key={i} kind="failure">{m}</Said>)}
					</>
				)}
				{pending?.notice && <Said kind="failure">{pending.notice}</Said>}
				{pending && !pending.notice && !stale && (pending.withdrawing || !report?.active) && (
					<p role="status">{pending.withdrawing ? copy.withdrawing : copy.waiting}</p>
				)}
				{ended &&
					(ended.kind ? <Said kind={ended.kind}>{ended.said}</Said> : <p role="status">{ended.said}</p>)}
			</section>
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
