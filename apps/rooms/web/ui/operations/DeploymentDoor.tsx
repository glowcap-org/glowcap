// The way from the directory pane to the Deployment page, with how the
// deployment stands, once that is known. Either link to the directory opens it.
import { deploymentLead } from "../../../lib/text/ops.ts";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import { kept, useArrived } from "../behavior/lazy.ts";
import { DEPLOYMENT_PAGE, paneForCap } from "../state/operations/panes.ts";
import { OpsDoor } from "./Subpage.tsx";

/** How the deployment stands, for the door to it. */
const loadDeploymentStanding = kept(() => import("./deployment/Standing.tsx"));

export function DeploymentDoor({ cap, link }: {
	cap: OperationsCapability;
	/** The directory link the report is read through. */
	link: string | null;
}) {
	const now = useArrived(loadDeploymentStanding);
	return (
		<OpsDoor
			pane={paneForCap(cap)}
			page={DEPLOYMENT_PAGE}
			icon="wrench"
			lead={deploymentLead}
			standing={now && <now.DeploymentStanding link={link} />}
		/>
	);
}
