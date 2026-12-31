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
// operator's carries what approves a repair. It reads its own report, so it
// opens without waiting for either link's rows.
//
// The page's own trouble journal belongs to the address rather than to either
// capability, so it stands under whichever half drew.

import { type ReactNode, Suspense, useEffect } from "react";
import type { DiagnosticRow } from "../../../lib/operator/server_rows.ts";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import type { RoomsOperatorState, TroubleRow } from "../state/operations/capabilities.ts";
import { arriving, kept, prefetch } from "../behavior/lazy.ts";
import { loadDiagnosticsPane, loadOperatorBody } from "./loads.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";
import { Section } from "./Section.tsx";
import { TroubleList } from "./TroubleList.tsx";
import { DeploymentDoor } from "./DeploymentDoor.tsx";
import { InspectSection } from "./InspectSection.tsx";
import { OperatorActivityProvider, useOperatorActivity } from "./operator_activity.tsx";
import { OpsHead, OpsUnread } from "./Head.tsx";
import { DEPLOYMENT_PAGE, type OpsPageFace } from "../state/operations/panes.ts";
import { useRoomsState } from "../state/use_state.ts";
import {
	inspectAdmission,
	inspectLead,
	operatorLead,
	opsBrowserTroubleTitle,
	opsDirectoryHoldingsLoading,
	opsInspectPane,
	opsOperatorPane,
	opsOperatorStateLoading,
	opsPanePart,
	opsUnread,
	opsWorkBudgetsKept,
} from "../../../lib/text/ops.ts";

const loadDeployment = kept(() => import("./Deployment.tsx"));

const OperatorBody = arriving(loadOperatorBody, (module) => module.OperatorBody);
const DiagnosticsPane = arriving(loadDiagnosticsPane, (module) => module.DiagnosticsPane);
const Deployment = arriving(loadDeployment, (module) => module.Deployment);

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
	const operatorUnread = useRoomsState((state) => state.opsRefused.operator != null);
	const selection = useRoomsState((state) => state.opsSelections.operator ?? null);
	// The link the deployment is read through. Another link reads it afresh.
	const reads = useRoomsState((state) => state.opsSelections[operatorHeld ? "operator" : "diagnostics"] ?? null);
	const wait = operatorHeld ? opsOperatorStateLoading : opsDirectoryHoldingsLoading;
	const cap = operatorHeld ? "operator" : "diagnostics";
	if (deployment) {
		return (operatorHeld || inspectHeld) && (
			// The card names the page that broke, so one over Deployment does not
			// stay when the reader goes back to the lists.
			<ErrorBoundary part={opsPanePart(DEPLOYMENT_PAGE.label)}>
				<Suspense fallback={<LoadingSurface what={wait} layout="pane" />}>
					<Deployment key={reads} link={reads} selection={operatorHeld ? selection : null} />
				</Suspense>
			</ErrorBoundary>
		);
	}
	const answered = operatorHeld ? operator !== null : rows !== null;
	const refused = !answered && (operatorHeld ? operatorUnread : unread);
	return (
		<OperatorActivityProvider>
			<div className="ops-pane">
				{/* One head and one door stand through every step the lists load in. */}
				<DirectoryHead cap={cap} status={refused}>
					{refused ? opsUnread(wait) : operatorHeld ? operatorLead : inspectLead}
				</DirectoryHead>
				<DeploymentDoor key={reads} cap={cap} link={reads} />
				<ErrorBoundary part={operatorHeld ? opsOperatorPane : opsInspectPane}>
					<Suspense fallback={<LoadingSurface what={wait} layout="pane" />}>
						{!answered && !refused && <LoadingSurface what={wait} layout="pane" />}
						{operatorHeld && operator !== null && (
							<OperatorBody
								key={operator.selection}
								state={operator}
							/>
						)}
						{operatorHeld && operator !== null && inspectHeld && unread && (rows == null
							? <OpsUnread cap="diagnostics" what={opsDirectoryHoldingsLoading} />
							: <OpsHead cap="diagnostics" status>{opsWorkBudgetsKept}</OpsHead>)}
						{operatorHeld && operator !== null && inspectHeld && rows != null && (
							<InspectSection
								id="operatorWorkBudgets"
								{...inspectAdmission}
								rows={rows.filter((row) => row.kind === "admission")}
							/>
						)}
						{!operatorHeld && rows !== null && <DiagnosticsPane rows={rows} />}
					</Suspense>
				</ErrorBoundary>
				{
					/* Failures with no reader-facing surface of their own land here
				   instead of dying in the console. No empty well is drawn: the absence
				   of a browser failure already says there is nothing to inspect. */
				}
				{trouble.length > 0 && (
					<Section title={opsBrowserTroubleTitle} wellId="pageTrouble">
						<TroubleList rows={trouble} />
					</Section>
				)}
			</div>
		</OperatorActivityProvider>
	);
}

/** The head over the directory's lists, which a sweep under way holds. */
function DirectoryHead({ cap, status, children }: {
	cap: OperationsCapability;
	status: boolean;
	children: ReactNode;
}) {
	const { sweeping } = useOperatorActivity();
	return <OpsHead cap={cap} status={status} held={cap === "operator" && sweeping}>{children}</OpsHead>;
}
