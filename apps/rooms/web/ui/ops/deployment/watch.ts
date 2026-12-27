// The controller's report as this page last read it. The directory only holds
// it, so a report can be missing, malformed, or older than the controller's own
// schedule allows, and each reader of it needs the same answer to which.
import { useEffect, useRef, useState } from "react";
import { useRoomsSession } from "../../controller/session.ts";
import { fresh, nextRead, reportLifetime } from "./interaction.ts";
import { parseReport, type Report } from "./report.ts";

export interface ReportWatch {
	/** The last report read. `null` when no controller publishes one, and
	 * undefined until the first answer. */
	readonly report: Report | null | undefined;
	/** A report has been read here. Saving an edit takes it away until the
	 * controller's next check, or for good when none is running, and its host
	 * still has the last step to read. */
	readonly seen: boolean;
	/** The directory did not answer the last read with a report. */
	readonly lost: boolean;
	/** What is held is older than the controller's schedule allows. One read
	 * that failed does not make it so. */
	readonly stale: boolean;
}

/** How long a page seen again waits for its first read before it judges a
 * report that went out of date only because nobody was reading. */
const RETURN_MS = 5_000;

/** Read the report at least every `every` milliseconds while the page is seen. */
export function useDeploymentReport(selection: string, every: number): ReportWatch {
	const session = useRoomsSession();
	const [report, setReport] = useState<Report | null>();
	const [seen, setSeen] = useState(false);
	const [lost, setLost] = useState(false);
	const [clock, setClock] = useState(Date.now);
	const [hidden, setHidden] = useState(() => document.hidden);
	const held = useRef<Report | null>(undefined);
	useEffect(() => {
		const turned = () => setHidden(document.hidden);
		document.addEventListener("visibilitychange", turned);
		return () => document.removeEventListener("visibilitychange", turned);
	}, []);
	useEffect(() => {
		if (hidden) return;
		let done = false;
		let timer: ReturnType<typeof setTimeout> | undefined;
		let expiry: ReturnType<typeof setTimeout> | undefined;
		const judge = (soonest: number) => {
			clearTimeout(expiry);
			if (held.current == null) return;
			const left = held.current.updated + reportLifetime - Date.now();
			expiry = setTimeout(() => setClock(Date.now()), Math.max(soonest, Math.min(reportLifetime, left)));
		};
		async function read() {
			let next: Report | null | undefined;
			try {
				next = parseReport(await session.deploymentSnapshot());
			} catch {
				// tolerant: a read that failed is a report that did not come, said as `lost`.
			}
			if (done) return;
			if (next !== undefined) setReport(held.current = next);
			if (next) setSeen(true);
			setLost(next === undefined);
			setClock(Date.now());
			judge(0);
			timer = setTimeout(read, nextRead(every, held.current, Date.now()));
		}
		judge(RETURN_MS);
		void read();
		return () => {
			done = true;
			clearTimeout(timer);
			clearTimeout(expiry);
		};
	}, [session, selection, every, hidden]);
	return { report, seen, lost, stale: !report || !fresh(report, clock) };
}
