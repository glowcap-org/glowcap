// The way from the directory pane to the Deployment page, with how the
// deployment stands. Either link to the directory opens it.
import { deploymentLead } from "../../../lib/text/deployment.ts";
import type { OperationsCapability } from "../application_data.ts";
import { loadDeployment } from "../chunks.ts";
import { DeploymentStanding } from "./deployment/Standing.tsx";
import { DEPLOYMENT_PAGE, paneForCap } from "./panes.ts";
import { OpsDoor } from "./Subpage.tsx";

export function DeploymentDoor({ cap, selection }: {
	cap: OperationsCapability;
	/** The operator selection that can act there, or null to look only. */
	selection: string | null;
}) {
	return (
		<OpsDoor
			pane={paneForCap(cap)}
			page={DEPLOYMENT_PAGE}
			icon="wrench"
			lead={deploymentLead}
			standing={<DeploymentStanding selection={selection} />}
			load={loadDeployment}
		/>
	);
}
