// A wait that has a destination: a code chunk, or a capability's first answer.
//
// The quiet sheen is the same one the operations pane already used for its
// first fetch, so a chunk load and a server round-trip feel like the same
// kind of pause. `pane` stands in for an operations pane, `page` for the
// content cell, `catalog` for the parts catalog inside Help.

import {
	createContext,
	type ReactNode,
	type RefObject,
	Suspense,
	useContext,
	useLayoutEffect,
	useMemo,
	useRef,
	useState,
} from "react";
import { ErrorBoundary } from "./ErrorBoundary.tsx";
import { loadingWhat } from "../../../lib/text/page.ts";
import { PRESENTATION, useProgress } from "../behavior/presentation.ts";

const SURFACES = {
	pane: "ops-pane ops-loading",
	page: "chunk-loading chunk-loading-page",
	catalog: "chunk-loading chunk-loading-catalog",
};
type LoadingLayout = keyof typeof SURFACES;

/** `since` is when the wait on screen began, or null while nothing here is
 * waiting. `pressed` once the reader has gone from one place inside to another. */
const WaitContext = createContext<{ since: RefObject<number | null>; pressed: boolean } | null>(null);

/** Makes one wait of the steps inside it. A page that loads its code and then
 * its first answer draws a new surface for each, and the reader has waited
 * since the first. `at` is where the reader is. The wait for the first place
 * stays quiet while it is short, and a press for another shows its wait at once,
 * as a tab does. */
export function OneWait({ at, children }: { at: string; children: ReactNode }) {
	const since = useRef<number | null>(null);
	const [entered, setEntered] = useState<string | null>(at);
	if (entered !== null && entered !== at) setEntered(null);
	const pressed = entered === null;
	return <WaitContext value={useMemo(() => ({ since, pressed }), [pressed])}>{children}</WaitContext>;
}

/** Whether to show the wait, and whether the surface before this one already
 * did. */
function useNoticed(now: boolean): { shown: boolean; already: boolean } {
	const wait = useContext(WaitContext);
	const pressed = now || wait?.pressed === true;
	const [takenOver] = useState(() => wait?.since.current != null);
	const [since] = useState(() => wait?.since.current ?? performance.now());
	const [left] = useState(() => PRESENTATION.busy - (performance.now() - since));
	// The surface before this one lets go in the same commit, ahead of this.
	useLayoutEffect(() => {
		if (wait == null) return;
		wait.since.current = since;
		return () => {
			// oxlint-disable-next-line react/exhaustive-deps -- the wait is a value both surfaces write, not a node
			wait.since.current = null;
		};
	}, [wait, since]);
	const noticed = left <= 0;
	const late = useProgress(!noticed && !pressed, left);
	return { shown: pressed || noticed || late, already: takenOver && (pressed || noticed) };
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

/** A list whose first answer is on its way, inside a part that is already here.
 * Its rows show only once the wait is long enough to notice. */
export function LoadingRows({ said }: { said: string }) {
	const shown = useProgress(true);
	return (
		<div className="loading-rows" role="status" data-quiet={!shown || undefined}>
			<LoadingLine said={shown ? said : ""} />
			<span className="loading-line" aria-hidden="true" />
		</div>
	);
}

/** Holds the place of what is coming. Its lines show only once the wait is
 * long enough to notice, so a quick load draws nothing that then leaves. A tab
 * its reader pressed shows them `now`, fading in from nothing: the press is
 * answered, and a quick load has hardly drawn them. */
export function LoadingSurface({ what, layout, now = false }: {
	what: string;
	layout: LoadingLayout;
	now?: boolean;
}) {
	const { shown, already } = useNoticed(now);
	return (
		<div
			className={SURFACES[layout]}
			data-quiet={!shown || undefined}
			data-arrival={shown && !already ? "appear" : undefined}
			role="status"
		>
			<span className="unseen">{shown ? loadingWhat(what) : ""}</span>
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
export function LatePart({ what, part = what, over, layout = "pane", now, waiting = false, wait, broke, children }: {
	/** What is coming, as its wait names it. */
	what: string;
	/** What it is, as its failure names it. */
	part?: string;
	/** What the part is showing, as `ErrorBoundary` takes it. */
	over?: string | null;
	layout?: LoadingLayout;
	/** Its reader pressed for it in place, so the wait shows at once. */
	now?: boolean;
	/** The code may be here, and its first answer is not. */
	waiting?: boolean;
	/** What holds the place, where the lines would not fit it. */
	wait?: ReactNode;
	/** Places the card that says it failed, as `ErrorBoundary` takes it. */
	broke?: (card: ReactNode) => ReactNode;
	children: ReactNode;
}) {
	const pending = wait === undefined ? <LoadingSurface what={what} layout={layout} now={now} /> : wait;
	return (
		<ErrorBoundary part={part} over={over} fallback={broke}>
			<Suspense fallback={pending}>{waiting ? pending : children}</Suspense>
		</ErrorBoundary>
	);
}
