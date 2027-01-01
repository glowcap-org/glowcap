// Which name the page calls the reader by when no one conversation is in view.

import type { DirId } from "../../rust/directory_id.ts";
import type { DirView } from "./directory.ts";

/** The directories that have granted the reader a name, in the order this tab
 * opened them. */
export function readerGrants(dirs: ReadonlyMap<DirId, DirView>): DirView[] {
	return [...dirs.values()].filter((held) => held.saidNick !== "");
}

/** The grant that names the reader for the whole page: the page's own
 * directory's where it has granted one, and the first otherwise. */
export function readerGrant(grants: readonly DirView[], home: DirId | null): DirView | null {
	return grants.find((held) => held.id === home) ?? grants[0] ?? null;
}
