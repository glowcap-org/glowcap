import { deployment as copy } from "../../../lib/text/deployment.ts";
import { useEffect, useState } from "react";
import { Link } from "react-router";
import { useRoomsSession } from "../controller/session.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { SectionTitle } from "./Section.tsx";
import {
	branches,
	parseReport,
	type Pending,
	receipt,
	remaining,
	type Report,
	resource,
	waiting,
} from "./deployment.ts";

export function Deployment({ selection }: { selection: string }) {
	const session = useRoomsSession();
	const [report, setReport] = useState<Report | null>();
	const [lost, setLost] = useState(false);
	const [pending, setPending] = useState<Pending>();
	const [notice, setNotice] = useState("");
	const [confirm, setConfirm] = useState("");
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
		const timer = setTimeout(expire, Math.max(0, Math.min(90000, report.updated + 90000 - Date.now())));
		document.addEventListener("visibilitychange", expire);
		return () => {
			clearTimeout(timer);
			document.removeEventListener("visibilitychange", expire);
		};
	}, [report?.updated]);
	const stale = lost || !report || Math.abs(clock - report.updated) >= 90000;
	const enabled = !stale && report?.accepting && !pending;
	const run = report?.execution;
	const showScope = run && waiting(report) && report?.accepting &&
		!report.steps.some((s) => ["blocked", "skipped", "unconfirmed"].includes(s.status));
	const stopping = pending?.action === "pause" || pending?.action === "cancel";
	const resumeReview = report?.revision + ":resume";
	const changes = report ? remaining(report) : [];
	async function request(node?: string, action?: Pending["action"]) {
		if (!report || stale || (pending && action !== "pause" && action !== "cancel") || (!action && !enabled)) return;
		setConfirm("");
		setPending({ revision: report.revision, node, action });
		setNotice("");
		const input = JSON.stringify({
			revision: report.revision,
			work: action ? { action } : node ? { action: "repair", node } : { action: "check" },
		});
		try {
			const reason = await session.runOperatorInventoryAction(selection, () => session.requestDeployment(input));
			if (reason) {
				setNotice(reason);
				setPending(undefined);
			}
		} catch {
			setPending(undefined);
			setNotice(copy.unknown);
		}
	}
	useEffect(() => {
		if (!pending || !report) return;
		const message = receipt(pending, report);
		if (message === undefined) return;
		setPending(undefined);
		setNotice(message);
	}, [pending, report]);
	function repair(node: string, title: string, changes?: ReturnType<typeof branches>[number]["changes"]) {
		if (!report?.repair) return null;
		const id = report.revision + ":" + node;
		if (confirm !== id) {
			return <Button variant="quiet" disabled={!enabled} onClick={() => setConfirm(id)}>{copy.review}</Button>;
		}
		return (
			<div className="deployment-review">
				{changes?.map((row) => (
					<div key={row.key}>
						<strong>{row.title}</strong>
						{row.messages.map((step, i) => <p key={i}>{step.message}</p>)}
					</div>
				))}
				<p>{copy.confirm(title)} {node.startsWith("bot") && copy.restart}</p>
				<div className="actions">
					<Button disabled={!enabled} onClick={() => void request(node)}>{copy.restore}</Button>
					<Button variant="quiet" onClick={() => setConfirm("")}>{copy.cancel}</Button>
				</div>
			</div>
		);
	}
	return (
		<div className="ops-pane deployment">
			<div className="deployment-head">
				<Link to={{ hash: "" }}>{copy.directory}</Link>
				<strong>{copy.title}</strong>
				<Button variant="quiet" disabled={!enabled} onClick={() => void request()}>{copy.check}</Button>
			</div>
			<section className="ops-section">
				{lost
					? (
						<Said kind="failure">
							{copy.lost}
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
						<p role="status">
							{stale
								? copy.stale
								: !report.accepting
								? report.summary
								: report.steps.some((s) => ["blocked", "skipped", "unconfirmed"].includes(s.status))
								? copy.blocked
								: showScope
								? copy.repairFor(resource(run.node))
								: report.steps.some((s) => s.status === "planned")
								? copy.attention
								: report.summary}
						</p>
						<span className="entry-meta">{copy.updated} {new Date(report.updated).toLocaleString()}</span>
						{run && (
							<div className="deployment-review">
								<strong>
									{copy.runs[run.state]}
									{showScope ? "" : " " + resource(run.node)}
								</strong>
								{run.pending && <p>{copy.progress(resource(run.pending))}</p>}
								{run.state !== "verified" && run.completed.length > 0 && (
									<details>
										<summary>{copy.completed(run.completed.length)}</summary>
										<p>{run.completed.map(resource).join(", ")}</p>
									</details>
								)}
								{run.state === "running" && <p>{copy.stopping}</p>}
								{waiting(report) && report.accepting && !report.resume && (
									<p>{report.cancel ? copy.changed : copy.hostRepair}</p>
								)}
								{confirm === resumeReview && changes.map((step, i) => (
									<p key={i}>
										<strong>{resource(step.target)}</strong> {step.message}
									</p>
								))}
								<div className="actions">
									{report.pause && (
										<Button
											disabled={stale || stopping}
											onClick={() => void request(undefined, "pause")}
										>
											{copy.pause}
										</Button>
									)}
									{report.resume && (changes.length && confirm !== resumeReview
										? (
											<Button disabled={!enabled} onClick={() => setConfirm(resumeReview)}>
												{copy.reviewResume}
											</Button>
										)
										: (
											<Button
												disabled={!enabled}
												onClick={() => void request(run.node, "resume")}
											>
												{changes.length ? copy.resume : copy.verify}
											</Button>
										))}
									{report.cancel && (
										<Button
											variant="quiet"
											disabled={stale || stopping}
											onClick={() => void request(undefined, "cancel")}
										>
											{copy.cancelRepair}
										</Button>
									)}
								</div>
							</div>
						)}
						{!!report.history?.length && (
							<details>
								<summary>{copy.history}</summary>
								{report.history.map((item) => (
									<p key={item.id}>
										{copy.runs[item.state]} {resource(item.node)}{" "}
										<span className="entry-meta">{new Date(item.updated).toLocaleString()}</span>
									</p>
								))}
							</details>
						)}
						{report.failure && run?.state === "blocked" && <Said kind="failure">{report.failure}</Said>}
						{report.steps.filter((s) => s.target === "deployment").map((s, i) => (
							<p key={i}>{s.message}</p>
						))}
					</>
				)}
				{pending && !stale && <p role="status">{copy.waiting}</p>}
				{notice && <p role="status">{notice}</p>}
			</section>
			{report?.target && report.dependencies &&
				branches(report.target, report.steps, report.dependencies).map((group) => {
					const { rows } = group;
					return (
						<section className="ops-section" key={group.key}>
							<SectionTitle>
								{group.title}{" "}
								({rows.filter((r) => r.state === copy.states.reconciled).length}/{rows.length})
								{rows.length > 1 && <span data-state={group.state}>{group.state}</span>}
							</SectionTitle>
							{group.repair && repair(group.key, group.title, group.changes)}
							<div className="well deployment-branches">
								{rows.map((row) => {
									return (
										<details key={row.key}>
											<summary>
												<strong>{row.title}</strong>{" "}
												<span className="entry-meta" data-state={row.state}>{row.state}</span>
											</summary>
											<p>{row.detail}</p>
											{row.messages.map((step, i) => <p key={i}>{step.message}</p>)}
											{row.state === copy.states.modified && (row.key.startsWith("retire/")
												? <p>{copy.host}</p>
												: row.needs.length
												? <p>{copy.needs(row.needs)}</p>
												: repair(row.key, row.title))}
											{row.state === copy.states.blocked && (
												<Button
													variant="quiet"
													disabled={!enabled}
													onClick={() => void request()}
												>
													{copy.check}
												</Button>
											)}
										</details>
									);
								})}
							</div>
						</section>
					);
				})}
			{report?.target && (
				<details>
					<summary>{copy.saved}</summary>
					<pre>{JSON.stringify(report.target,null,2)}</pre>
					<p className="hint">{copy.edit}</p>
				</details>
			)}
		</div>
	);
}
