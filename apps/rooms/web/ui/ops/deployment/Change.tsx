// How the host changes what it saved. This page can only restore the saved
// settings, so it gives the commands that replace them.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { CopyField } from "../../Copy.tsx";
import { Section } from "./parts.tsx";

/** The version comes from the copied file, never from this page's report. A
 * newer report would name a version the reader's edit was not made from. */
export function Change() {
	return (
		<Section id="deploymentChange" title={copy.change}>
			<p className="hint guidance">{copy.changeWhere}</p>
			<ol className="deployment-change">
				{copy.changeSteps.map(({ say, command }) => (
					<li key={command}>
						<p>{say}</p>
						<CopyField text={command} label={copy.copyCommand(command)} compact={false} />
					</li>
				))}
			</ol>
		</Section>
	);
}
