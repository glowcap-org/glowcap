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
import { loadingWhat } from "../../lib/text/page.ts";
import { PRESENTATION, useProgress } from "./presentation.ts";

type LoadingLayout = "pane" | "page" | "catalog";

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
			wait.since.current = null;
		};
	}, [wait, since]);
	const noticed = left <= 0;
	const late = useProgress(!noticed && !pressed, left);
	return { shown: pressed || noticed || late, already: takenOver && (pressed || noticed) };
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
	const surface = layout === "pane"
		? "ops-pane ops-loading"
		: layout === "page"
		? "chunk-loading chunk-loading-page"
		: "chunk-loading chunk-loading-catalog";
	return (
		<div
			className={surface}
			data-quiet={!shown || undefined}
			data-arrival={shown && !already ? "appear" : undefined}
			role="status"
		>
			<span className="unseen">{shown ? loadingWhat(what) : ""}</span>
			<span className="ops-loading-line lead-line" aria-hidden="true" />
			<div className="group well" aria-hidden="true">
				<span className="ops-loading-line title-line" />
				<span className="ops-loading-line" />
				<span className="ops-loading-line short-line" />
			</div>
		</div>
	);
}

/** An operations pane whose first answer has not arrived, or whose chunk is
 * still on the way. Same shape either way. */
export function OpsLoading({ what }: { what: string }) {
	return <LoadingSurface what={what} layout="pane" />;
}

/** The placeholder and the result occupy the same slot. Each paints its own
 * arrival, including the result when a lazy chunk is already warm. */
export function DeferredSurface({ what, layout, now, waiting = false, children }: {
	what: string;
	layout: LoadingLayout;
	now?: boolean;
	waiting?: boolean;
	children: ReactNode;
}) {
	const pending = <LoadingSurface what={what} layout={layout} now={now} />;
	return (
		<Suspense fallback={pending}>
			{waiting ? pending : <div className="surface-result" data-arrival="fade">{children}</div>}
		</Suspense>
	);
}
