// The controller's report as this page last read it. The directory only holds
// it, so a report can be missing, malformed, or older than the controller's own
// schedule allows, and each reader of it needs the same answer to which.
import { useEffect, useState } from "react";
import { useRoomsSession } from "../../controller/session.ts";
import { fresh, nextRead, reportLifetime } from "./interaction.ts";
import { parseReport, type Report } from "./report.ts";

export interface ReportWatch {
	/** The last report read. `null` when no controller publishes one, and
	 * undefined until the first answer. */
	readonly report: Report | null | undefined;
	/** The directory did not answer the last read with a report. */
	readonly lost: boolean;
	/** What is held may no longer be true. */
	readonly stale: boolean;
}

/** Read the report at least every `every` milliseconds while the page is seen. */
export function useDeploymentReport(selection: string, every: number): ReportWatch {
	const session = useRoomsSession();
	const [report, setReport] = useState<Report | null>();
	const [lost, setLost] = useState(false);
	const [clock, setClock] = useState(Date.now);
	const [hidden, setHidden] = useState(() => document.hidden);
	useEffect(() => {
		const turned = () => {
			setClock(Date.now());
			setHidden(document.hidden);
		};
		document.addEventListener("visibilitychange", turned);
		return () => document.removeEventListener("visibilitychange", turned);
	}, []);
	useEffect(() => {
		if (hidden) return;
		let done = false;
		let timer: ReturnType<typeof setTimeout> | undefined;
		let held: Report | null | undefined;
		async function read() {
			let next: Report | null | undefined;
			try {
				next = parseReport(await session.deploymentSnapshot());
			} catch {
				// tolerant: a read that failed is a report that did not come, said as `lost`.
			}
			if (done) return;
			if (next !== undefined) setReport(held = next);
			setLost(next === undefined);
			setClock(Date.now());
			timer = setTimeout(read, nextRead(every, held, Date.now()));
		}
		void read();
		return () => {
			done = true;
			clearTimeout(timer);
		};
	}, [session, selection, every, hidden]);
	const updated = report?.updated;
	useEffect(() => {
		if (updated === undefined) return;
		const left = updated + reportLifetime - Date.now();
		const timer = setTimeout(() => setClock(Date.now()), Math.max(0, Math.min(reportLifetime, left)));
		return () => clearTimeout(timer);
	}, [updated]);
	return { report, lost, stale: lost || !report || !fresh(report, clock) };
}
