// How the host changes what it saved. This page can only restore the saved
// settings, so it gives the commands that replace them.
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { CopyField } from "../../Copy.tsx";

/** The steps, for the one version of the settings this page is showing. The
 * host refuses the edit when another version was saved in the meantime. */
export function Change({ generation }: { generation: string }) {
	return (
		<div className="ops-kind-group">
			<h4 className="group-label">{copy.change}</h4>
			<p className="hint guidance">{copy.changeWhere}</p>
			<ol className="deployment-change">
				{copy.changeSteps(generation).map(({ say, label, command }) => (
					<li key={label}>
						<p>{say}</p>
						<CopyField text={command} label={label} compact={false} />
					</li>
				))}
			</ol>
		</div>
	);
}
