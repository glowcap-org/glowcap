// The live objects a line links, under its text. Their views are a chunk of
// their own (`LiveLine.tsx`) that the first line linking an object loads.
// Until it is here, the line holds the place of each card it will draw, so
// the views arriving move nothing.
import { memo, Suspense } from "react";
import type { LineLink } from "../../../lib/archive/record.ts";
import { liveLinePart } from "../../../lib/text/live_parts.ts";
import { arriving } from "../behavior/lazy.ts";
import { loadLiveLine } from "./loads.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { drawsCard } from "./drawn.ts";
import { LiveLinesBox } from "./LiveLinesBox.tsx";
import { LiveWaitingCard } from "./LiveWaiting.tsx";

export interface LiveLinesProps {
	readonly links: readonly LineLink[];
	readonly hasText: boolean;
	readonly convKey: string;
	readonly from: string;
	readonly lineThread?: string;
}

const Drawn = arriving(loadLiveLine, (module) => module.LiveLineViews);

/** The card an object waits in, once for each link the line will draw, where
 * its view will stand. */
function Places({ links, hasText }: Pick<LiveLinesProps, "links" | "hasText">) {
	const drawn = links.filter(([word]) => drawsCard(word));
	if (drawn.length === 0) return null;
	return (
		<LiveLinesBox hasText={hasText}>
			{drawn.map(([word, link]) => (
				<div className="live-line" key={`${word} ${link}`}>
					<LiveWaitingCard />
				</div>
			))}
		</LiveLinesBox>
	);
}

/** The views of the links on a line `from` posted in the conversation `convKey`. */
export const LiveLines = memo(function LiveLines(props: LiveLinesProps) {
	return (
		<ErrorBoundary part={liveLinePart}>
			<Suspense fallback={<Places links={props.links} hasText={props.hasText} />}>
				<Drawn {...props} />
			</Suspense>
		</ErrorBoundary>
	);
});
