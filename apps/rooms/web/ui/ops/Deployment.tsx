import { deployment as copy } from "../../../lib/text/deployment.ts";
import { useEffect, useState } from "react";
import { Link } from "react-router";
import { useRoomsSession } from "../controller/session.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { SectionTitle } from "./Section.tsx";
import { branches, parseReport, type Pending, receipt, type Report, resource } from "./deployment.ts";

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
	const enabled = !stale && !pending;
	async function request(node?: string) {
		if (!report) return;
		const approval = node ? { request: report.revision, node } : report.active;
		if (!approval || (node && (!enabled || !report.offers[node]))) return;
		setConfirm("");
		setPending(node ? approval : { ...approval, withdrawing: true });
		setNotice("");
		const input = JSON.stringify({
			revision: report.revision,
			work: node ? { action: "approve", node } : { action: "withdraw" },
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
		if (!pending || report === undefined) return;
		const message = report === null ? copy.unconfirmed : receipt(pending, report);
		if (message === undefined) return;
		setPending(undefined);
		setNotice(message);
	}, [pending, report]);
	function repair(node: string, title: string, changes?: ReturnType<typeof branches>[number]["changes"]) {
		if (!report?.offers[node]) return null;
		const id = report.revision + ":" + node;
		if (confirm !== id) {
			return <Button variant="quiet" disabled={!enabled} onClick={() => setConfirm(id)}>{copy.review}</Button>;
		}
		return (
			<div className="deployment-review">
				{changes?.map((row) => (
					<div key={row.key}>
						<strong>{row.title}</strong>
						{row.messages.map((step, i) => <p key={i}>{step}</p>)}
					</div>
				))}
				<p>{copy.confirm(title)}</p>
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
				{report?.active && (
					<Button
						variant="quiet"
						disabled={!!pending?.withdrawing}
						onClick={() => void request()}
					>
						{copy.withdraw}
					</Button>
				)}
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
						<p role="status">{stale ? copy.stale : report.summary}</p>
						<span className="entry-meta">{copy.updated} {new Date(report.updated).toLocaleString()}</span>
						{report.active && <p>{copy.stopping(resource(report.active.node))}</p>}
						{report.conditions.deployment?.messages.map((m, i) => <Said key={i} kind="failure">{m}</Said>)}
					</>
				)}
				{pending && !stale && <p role="status">{copy.waiting}</p>}
				{confirm && report && !stale && !confirm.startsWith(report.revision + ":")
					? <p role="status">{copy.expired}</p>
					: notice && <p role="status">{notice}</p>}
			</section>
			{report?.target &&
				branches(report.target, report.conditions).map((group) => {
					const { rows } = group;
					return (
						<section className="ops-section" key={group.key}>
							<SectionTitle>
								{group.title}{" "}
								({rows.filter((r) => r.state === copy.states.reconciled).length}/{rows.length})
								{rows.length > 1 && <span data-state={group.state}>{group.state}</span>}
							</SectionTitle>
							{group.changes.length > 1 && repair(group.key, group.title, group.changes)}
							<div className="well deployment-branches">
								{rows.map((row) => {
									return (
										<details key={row.key}>
											<summary>
												<strong>{row.title}</strong>{" "}
												<span className="entry-meta" data-state={row.state}>{row.state}</span>
											</summary>
											<p>{row.detail}</p>
											{row.messages.map((step, i) => <p key={i}>{step}</p>)}
											{row.needs.length > 0
												? <p>{copy.needs(row.needs)}</p>
												: row.state === copy.states.modified && (row.key.startsWith("stop/")
													? <p>{copy.host}</p>
													: repair(row.key, row.title))}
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
