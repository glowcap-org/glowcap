// A wait that has a destination: a code chunk, or a capability's first answer.
//
// The quiet sheen is the same one the operations pane already used for its
// first fetch, so a chunk load and a server round-trip feel like the same
// kind of pause. `pane` stands in for an operations pane, `page` for the
// content cell, `catalog` for the parts catalog inside Help.

import { createContext, type ReactNode, Suspense, useContext, useLayoutEffect, useState } from "react";
import { ErrorBoundary } from "./ErrorBoundary.tsx";
import { loadingWhat } from "../../../lib/text/page.ts";

const SURFACES = {
	pane: "ops-pane ops-loading",
	page: "chunk-loading chunk-loading-page",
	catalog: "chunk-loading chunk-loading-catalog",
};
type LoadingLayout = keyof typeof SURFACES;

/** A chunk and its first answer can replace one another in one commit.
 * Fade in once across that handoff, even when the next surface mounts
 * before the previous one's cleanup. */
function waitGroup() {
	let count = 0;
	return {
		active: () => count > 0,
		enter() {
			count++;
			return () => {
				count--;
			};
		},
	};
}
const WaitContext = createContext<ReturnType<typeof waitGroup> | null>(null);

export function OneWait({ children }: { children: ReactNode }) {
	const [active] = useState(waitGroup);
	return <WaitContext value={active}>{children}</WaitContext>;
}

function useContinuation() {
	const active = useContext(WaitContext);
	const [continued] = useState(() => active?.active() === true);
	useLayoutEffect(() => active?.enter(), [active]);
	return continued;
}

/** One line standing in for words on their way, inside a card or a row already
 * drawn at its own size. `said` is what a screen reader hears of it. */
export function LoadingLine({ said }: { said: string }) {
	return (
		<>
			<span className="unseen">{said}</span>
			<span className="loading-line short-line" aria-hidden="true" />
		</>
	);
}

/** Hold the space immediately. The normal entrance fade keeps fast answers quiet. */
export function LoadingRows({ said }: { said: string }) {
	return (
		<div className="loading-rows" role="status" data-arrival="appear">
			<LoadingLine said={said} />
			<span className="loading-line" aria-hidden="true" />
		</div>
	);
}

export function LoadingSurface({ what, layout }: { what: string; layout: LoadingLayout }) {
	const continued = useContinuation();
	return (
		<div className={SURFACES[layout]} data-arrival={continued ? undefined : "appear"} role="status">
			<span className="unseen">{loadingWhat(what)}</span>
			<span className="loading-line lead-line" aria-hidden="true" />
			<div className="group well" aria-hidden="true">
				<span className="loading-line title-line" />
				<span className="loading-line" />
				<span className="loading-line short-line" />
			</div>
		</div>
	);
}

/** The one way a part waits for its own download: the inside of a card, a tab
 * or a page. What opens it is drawn at once and keeps what has to outlast it,
 * such as a press under way or how it closes. This holds its place until the
 * code is here, and says so with a way to try again if it never comes.
 * `behavior/lazy.ts` keeps the downloads. */
export function LatePart({ what, part = what, over, layout = "pane", waiting = false, wait, broke, children }: {
	/** What is coming, as its wait names it. */
	what: string;
	/** What it is, as its failure names it. */
	part?: string;
	/** What the part is showing, as `ErrorBoundary` takes it. */
	over?: string | null;
	layout?: LoadingLayout;
	/** The code may be here, and its first answer is not. */
	waiting?: boolean;
	/** What holds the place, where the lines would not fit it. */
	wait?: ReactNode;
	/** Places the card that says it failed, as `ErrorBoundary` takes it. */
	broke?: (card: ReactNode) => ReactNode;
	children: ReactNode;
}) {
	const pending = wait === undefined ? <LoadingSurface what={what} layout={layout} /> : wait;
	return (
		<ErrorBoundary part={part} over={over} fallback={broke}>
			<Suspense fallback={pending}>{waiting ? pending : children}</Suspense>
		</ErrorBoundary>
	);
}
