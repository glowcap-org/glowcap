// A wait that has a destination: a code chunk, or a capability's first answer.
//
// The quiet sheen is the same one the operations pane already used for its
// first fetch, so a chunk load and a server round-trip feel like the same
// kind of pause. `pane` stands in for an operations pane, `page` for the
// content cell, `catalog` for the parts catalog inside Help.

import { type ReactNode, Suspense } from "react";
import { loadingWhat } from "../../lib/text/page.ts";

type LoadingLayout = "pane" | "page" | "catalog";

export function LoadingSurface({ what, layout }: { what: string; layout: LoadingLayout }) {
	const surface = layout === "pane"
		? "ops-pane ops-loading"
		: layout === "page"
		? "chunk-loading chunk-loading-page"
		: "chunk-loading chunk-loading-catalog";
	return (
		<div className={surface} data-arrival="fade" role="status" aria-live="polite" aria-label={loadingWhat(what)}>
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
export function DeferredSurface({ what, layout, waiting = false, children }: {
	what: string;
	layout: LoadingLayout;
	waiting?: boolean;
	children: ReactNode;
}) {
	const pending = <LoadingSurface what={what} layout={layout} />;
	return (
		<Suspense fallback={pending}>
			{waiting ? pending : <div className="surface-result" data-arrival="fade">{children}</div>}
		</Suspense>
	);
}
