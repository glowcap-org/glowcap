// How the host changes what it saved. This page can only restore the saved
// settings, so it gives the commands that replace them.
import { Fragment, type Ref } from "react";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { Button } from "../../controls/Button.tsx";
import { CopyField } from "../../controls/Copy.tsx";
import { still } from "../../behavior/motion.ts";
import { Section } from "../Section.tsx";

const SECTION = "deploymentChange";

/** Goes to the step that prints the plan, which stops or removes a bot. It is
 * a button because the address's fragment belongs to Rooms' own links. */
export function ToPlan() {
	return (
		<Button
			variant="link"
			className="inline-link"
			onClick={() => {
				const step = document.querySelector<HTMLElement>(`#${SECTION} li:last-child .copy-field`);
				step?.focus({ preventScroll: true });
				step?.scrollIntoView({ block: "center", behavior: still() ? "auto" : "smooth" });
			}}
		>
			{copy.toPlan}
		</Button>
	);
}

/** A command breaks only at its spaces, since a flag cut after its dashes
 * reads as two words to someone typing it at the host. */
function Words({ of }: { of: string }) {
	return of.split(" ").map((word, at) => (
		<Fragment key={at}>
			{at > 0 && " "}
			<span className="deployment-word">{word}</span>
		</Fragment>
	));
}

/** The version comes from the copied file, never from this page's report. A
 * newer report would name a version the reader's edit was not made from. */
export function Change({ held }: { held: Ref<HTMLElement> }) {
	return (
		<Section arrives ref={held} id={SECTION} title={copy.change}>
			<p className="hint guidance">
				{copy.changeWhere}{" "}
				<a href={copy.changeGuide.href} target="_blank" rel="noreferrer">{copy.changeGuide.text}</a>
			</p>
			<ol className="deployment-change">
				{copy.changeSteps.map(({ say, note, command }) => (
					<li key={command}>
						<p>{say}</p>
						<p className="entry-meta">{note}</p>
						<CopyField
							text={command}
							drawn={<Words of={command} />}
							label={copy.copyCommand(command)}
							compact={false}
						/>
					</li>
				))}
			</ol>
		</Section>
	);
}
