// The directory pane: what this directory holds, and the authority to change
// it.
//
// Two capabilities fill this one address, and they list the same inventories:
// the operator's rows carry the handles that retire them, and inspect's do
// not. So a tab holding operator is shown the operator's page, because
// drawing the read-only one beside it would be the same rooms twice with only
// one of the two able to act. Inspect's work budgets are the one inventory the
// operator does not list, so a tab holding both sees them under the operator's
// page. A tab holding only inspect is shown that page with nothing to press.
// The Deployment page follows the same rule: either opens it, and only the
// operator's carries what approves a repair. Each waits for its link's own rows,
// so another link opens the page afresh.
//
// The page's own trouble journal belongs to the address rather than to either
// capability, so it stands under whichever half drew.

import { lazy, Suspense, useEffect, useSyncExternalStore } from "react";
import type { DiagnosticRow } from "../../../lib/room/client.ts";
import type { RoomsOperatorState, TroubleRow } from "./capabilities.ts";
import { loadDeployment, loadDiagnosticsPane, loadOperatorBody, prefetch } from "../chunks.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { OpsLoading } from "./Loading.tsx";
import { SectionTitle } from "./Section.tsx";
import { InspectSection } from "./InspectSection.tsx";
import { OpsHead, OpsUnread } from "./Head.tsx";
import { DEPLOYMENT_PAGE, type OpsPageFace } from "./panes.ts";
import { useRoomsState } from "../hooks.ts";
import { useRoomsSession } from "../controller/session.ts";
import { opsBrowserTroubleTitle } from "../../../lib/text/ops.ts";
import {
	inspectAdmission,
	opsDirectoryHoldingsLoading,
	opsInspectPane,
	opsOperatorInventoryUnavailable,
	opsOperatorInventoryWaiting,
	opsOperatorPane,
	opsOperatorStateLoading,
	opsWorkBudgetsKept,
} from "../../../lib/text/ops.ts";

const OperatorBody = lazy(() => loadOperatorBody());
const DiagnosticsPane = lazy(() => loadDiagnosticsPane());
const Deployment = lazy(() => loadDeployment());

function OperatorInventoryPending() {
	const session = useRoomsSession();
	const activity = session.operatorActivity;
	const status = useSyncExternalStore(activity.subscribe, activity.snapshot, activity.snapshot);
	const waiting = status.reading || status.sweeping;
	return (
		<OpsHead cap="operator" held={waiting} status>
			<span role="status">{waiting ? opsOperatorInventoryWaiting : opsOperatorInventoryUnavailable}</span>
		</OpsHead>
	);
}

export function OperatorPane(
	{ page, operatorHeld, operator, inspectHeld, rows, trouble }: {
		/** The page under this pane the address names, for a tab that holds it. */
		page: OpsPageFace | undefined;
		operatorHeld: boolean;
		operator: RoomsOperatorState | null;
		inspectHeld: boolean;
		rows: readonly DiagnosticRow[] | null;
		trouble: readonly TroubleRow[];
	},
) {
	const deployment = page === DEPLOYMENT_PAGE;
	useEffect(() => {
		if (deployment) prefetch(loadDeployment);
		else if (operatorHeld) prefetch(loadOperatorBody);
		else if (inspectHeld) prefetch(loadDiagnosticsPane);
	}, [deployment, operatorHeld, inspectHeld]);
	const unread = useRoomsState((state) => state.opsRefused.diagnostics != null);
	const wait = operatorHeld ? opsOperatorStateLoading : opsDirectoryHoldingsLoading;
	const crash = operatorHeld ? opsOperatorPane : opsInspectPane;
	return (
		<div className="ops-pane">
			<ErrorBoundary part={crash}>
				<Suspense fallback={<OpsLoading what={wait} />}>
					{operatorHeld
						? (operator === null
							? <OperatorInventoryPending />
							: deployment
							? <Deployment key={operator.selection} selection={operator.selection} />
							: (
								<>
									<OperatorBody state={operator} />
									{inspectHeld && unread && (rows == null
										? <OpsUnread cap="diagnostics" what={opsDirectoryHoldingsLoading} />
										: <OpsHead cap="diagnostics" status>{opsWorkBudgetsKept}</OpsHead>)}
									{inspectHeld && rows != null && (
										<InspectSection
											id="operatorWorkBudgets"
											{...inspectAdmission}
											rows={rows.filter((row) => row.kind === "admission")}
										/>
									)}
								</>
							))
						: inspectHeld
						? (rows === null
							? unread
								? <OpsUnread cap="diagnostics" what={opsDirectoryHoldingsLoading} />
								: <OpsLoading what={opsDirectoryHoldingsLoading} />
							: deployment
							? <Deployment selection={null} />
							: <DiagnosticsPane rows={rows} />)
						: null}
				</Suspense>
			</ErrorBoundary>
			{!deployment && trouble.length > 0 && (
				<>
					{
						/* Failures with no reader-facing surface of their own land here
				   instead of dying in the console, newest first, repeats folded
				   into a count. No empty well is drawn: the absence of a browser
				   failure already says there is nothing to inspect. */
					}
					<section className="ops-section">
						<SectionTitle>{opsBrowserTroubleTitle}</SectionTitle>
						<div className="group well" id="pageTrouble">
							<ul className="ops-trouble">
								{trouble.map((row, at) => (
									<li key={row.source + row.reason + String(at)}>
										<span className="ops-kind">{row.source}</span>
										<span className="ops-note">{row.reason}</span>
										{row.count > 1 && <span className="ops-trouble-count">×{row.count}</span>}
									</li>
								))}
							</ul>
						</div>
					</section>
				</>
			)}
		</div>
	);
}
