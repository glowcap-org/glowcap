// How the host changes what it saved. This page can only restore the saved
// settings, so it gives the commands that replace them.
import type { Ref } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { Button } from "../../Button.tsx";
import { CopyField } from "../../Copy.tsx";
import { still } from "../../motion.ts";
import { Section } from "./parts.tsx";

const SECTION = "deploymentChange";

/** Says which step prints the plan that stops or removes a bot, and goes to
 * it. It is a button because the address's fragment belongs to Rooms' own
 * links. */
export function ToPlan() {
	return (
		<>
			{copy.planUnder}
			<Button
				variant="link"
				className="inline-link"
				onClick={() => {
					const step = document.querySelector<HTMLElement>(`#${SECTION} li:last-child .copy-field`);
					step?.focus({ preventScroll: true });
					step?.scrollIntoView({ block: "center", behavior: still() ? "auto" : "smooth" });
				}}
			>
				{copy.change}
			</Button>
			{copy.planPrints}
		</>
	);
}

/** The version comes from the copied file, never from this page's report. A
 * newer report would name a version the reader's edit was not made from. */
export function Change({ held }: { held: Ref<HTMLElement> }) {
	return (
		<Section ref={held} id={SECTION} title={copy.change}>
			<p className="hint guidance">{copy.changeWhere}</p>
			<ol className="deployment-change">
				{copy.changeSteps.map(({ say, note, command }) => (
					<li key={command}>
						<p>{say}</p>
						<p className="entry-meta">{note}</p>
						<CopyField text={command} label={copy.copyCommand(command)} compact={false} />
					</li>
				))}
			</ol>
		</Section>
	);
}
