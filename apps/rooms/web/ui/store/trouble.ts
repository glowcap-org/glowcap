// The page's trouble journal: failures with nowhere better to land.
//
// The rule this enforces: a console line may accompany a reader-facing
// surface, never replace it. A cleanup that fails, a lease that will not
// release, a publisher that errors between status changes, none of those
// warrant a toast, and none should die in the console. They land
// here instead, bounded, deduplicated against the newest entry, and drawn by
// the operations page's diagnostics pane. Each new entry also writes one
// console warning, so a browser proof's output and an open console hold the
// reason without the pane being open.

import type { PageProjection } from "./projection.ts";

/** The ring keeps this many distinct troubles. The oldest fall off. */
const TROUBLE_KEPT = 50;

/** File one trouble. A repeat of the newest entry folds into its count, so a
 * failure loop reads as one line with a number instead of a full ring, and as
 * one console warning. */
export function noteTrouble(projection: PageProjection, source: string, reason: string): void {
	const rows = projection.get().trouble;
	const newest = rows[0];
	if (newest !== undefined && newest.source === source && newest.reason === reason) {
		projection.set({ trouble: [{ ...newest, count: newest.count + 1 }, ...rows.slice(1)] });
		return;
	}
	projection.set({ trouble: [{ source, reason, count: 1 }, ...rows.slice(0, TROUBLE_KEPT - 1)] });
	console.warn(`rooms: trouble: ${source}: ${reason}`);
}
