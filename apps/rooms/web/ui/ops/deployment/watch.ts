// The controller's report as this page last read it. The directory only holds
// it, so a report can be missing, malformed, or older than the controller's own
// schedule allows, and each reader of it needs the same answer to which.
import { useEffect, useRef, useState } from "react";
import { useRoomsSession } from "../../controller/session.ts";
import { fresh, nextRead, reportLifetime } from "./interaction.ts";
import { parseReport, type Report } from "./report.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { deployment as copy } from "../../../../lib/text/deployment.ts";

export interface ReportWatch {
	/** The last report read. `null` when no controller publishes one, and
	 * undefined until the first answer. */
	readonly report: Report | null | undefined;
	/** Why the last read brought no report: the refusal as the page says any
	 * refusal, or that the answer was not a report. Empty when it brought one. */
	readonly lost: string;
	/** What is held is older than the controller's schedule allows. One read
	 * that failed does not make it so. */
	readonly stale: boolean;
}

/** How long a page seen again waits for its first read before it judges a
 * report that went out of date only because nobody was reading. */
const RETURN_MS = 5_000;

/** The last report each session read and the link it came through, so the
 * door and the page it opens each start from what the other read. */
const lastRead = new WeakMap<object, { link: string | null; report: Report | null }>();

/** Read the report through `link` at least every `every` milliseconds while the
 * page is seen. Another link is another directory, so whoever draws this gives
 * it a new key for one. */
export function useDeploymentReport(link: string | null, every: number): ReportWatch {
	const session = useRoomsSession();
	const [report, setReport] = useState(() => {
		const last = lastRead.get(session);
		return last?.link === link ? last.report : undefined;
	});
	const [lost, setLost] = useState("");
	const [clock, setClock] = useState(Date.now);
	const [hidden, setHidden] = useState(() => document.hidden);
	const held = useRef(report);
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
			let why = "";
			try {
				next = parseReport(await session.deploymentSnapshot());
			} catch (error) {
				why = refusalText(error);
			}
			if (done) return;
			if (next !== undefined) {
				setReport(held.current = next);
				lastRead.set(session, { link, report: next });
			}
			setLost(next === undefined && why === "" ? copy.malformed : why);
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
	}, [session, link, every, hidden]);
	return { report, lost, stale: !report || !fresh(report, clock) };
}
