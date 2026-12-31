// What a directory is called in the interface.

import { homeDirectoryName, peerFallback } from "../../../../lib/text/directory.ts";
import type { DirId } from "../../rust/directory_id.ts";
import { unescaped } from "../unescaped.ts";

/** What to call a directory in the interface.
 *
 * A locator is an address, not a name. Forty characters of designator cannot be
 * read aloud and two of them cannot be told apart at a glance, so a directory
 * is named by whatever part of it a person could actually say, and the exact
 * locator stays one copy away in Settings.
 *
 * The session's home directory is called that, and its address stays one copy
 * away in Settings. An empty locator names it too. */
export function directoryName(id: DirId, home: DirId | null): string {
	if (home !== null && id === home) return homeDirectoryName;
	const locator = id as string;
	if (locator === "") return homeDirectoryName;
	if (!locator.includes("://")) return unescaped(locator);
	const authority = unescaped(locator.slice(locator.indexOf("://") + 3).split("/")[0]);
	const dot = authority.lastIndexOf(".");
	const designator = dot < 0 ? authority : authority.slice(0, dot);
	const transport = dot < 0 ? "" : authority.slice(dot + 1);
	if (designator.length <= 24) return designator;
	return (transport || peerFallback) + " " + designator.slice(0, 4);
}
