// Shared vocabulary for archive sharing: the live pipe's kind is not the
// archive filter's record kind.

import type { ArchiveFilter } from "./scope.ts";

export const ARCHIVE_SHARE_KINDS = ["direct", "room", "standing"] as const;
/** A share the archive keeps until someone revokes it. */
export interface ArchiveDurableShareView {
	readonly id: string;
	readonly label: string;
	readonly filter: ArchiveFilter;
	readonly sturdyref: string;
}
