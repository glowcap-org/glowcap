// What a directory is called in the interface.

import { homeDirectoryName, peerFallback } from "../../../../lib/text/directory.ts";
import type { DirId } from "../../rust/directory_id.ts";

/** A locator is escaped for a wire, and what comes back out of one is not a name:
 * a port reads as `127.0.0.1%3A6000` until the escaping is undone. Undone only
 * for the name: the locator itself is copied and dialled exactly as it arrived,
 * from `DirId`, never from this. A malformed escape is left as it is rather than
 * throwing, because a directory that named itself badly still has to appear. */
function readable(text: string): string {
	try {
		return decodeURIComponent(text);
	} catch {
		return text;
	}
}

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
	if (!locator.includes("://")) return readable(locator);
	const authority = readable(locator.slice(locator.indexOf("://") + 3).split("/")[0]);
	const dot = authority.lastIndexOf(".");
	const designator = dot < 0 ? authority : authority.slice(0, dot);
	const transport = dot < 0 ? "" : authority.slice(dot + 1);
	if (designator.length <= 24) return designator;
	return (transport || peerFallback) + " " + designator.slice(0, 4);
}
