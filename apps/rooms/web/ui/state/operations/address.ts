// Where an address stands in the /ops namespace: not in it at all, on the
// index, on a pane's segment, or on a page under one. `Layout` reads this to decide
// what the content cell draws. The route owns what standing there does.
import { pagePath } from "../../browser/base_path.ts";
import type { DirId } from "../../rust/directory_id.ts";
import type { State } from "../store.ts";
import { unescaped } from "../unescaped.ts";

export function opsAddressOf(
	pathname: string,
): { on: false } | { on: true; segment: string | null; page: string | null } {
	const at = /^\/ops(?:\/([^/]+)(?:\/(.+?))?)?\/?$/.exec(pathname);
	if (at === null) return { on: false };
	const word = (part: string | undefined) => part === undefined ? null : unescaped(part);
	return { on: true, segment: word(at[1]), page: word(at[2]) };
}

/** Whether an Operations page is what is drawn, at the address bar's path or
 * another the browser gave. It stays there while another
 * conversation is selected behind it, so that drops none of its fields. */
export function onOperations(pathname?: string): boolean {
	return opsAddressOf(pagePath(pathname)).on;
}

/** Whether `key` is the conversation on the page now. Under an Operations
 * address one can be chosen with none on the page. */
export function standsIn(key: string, active: string | null): boolean {
	return key === active && !onOperations();
}

/** Whether the page shows a conversation of directory `dir`. */
export function pageOnDirectory({ activeKey, convs }: Pick<State, "activeKey" | "convs">, dir: DirId): boolean {
	return activeKey != null && !onOperations() && convs.get(activeKey)?.dir === dir;
}
