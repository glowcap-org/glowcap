// Shared vocabulary for archive sharing: the live pipe's kind is not the
// archive filter's record kind.

export type ArchiveConversationKind = "room" | "direct";

/** What a member's archive share covers. Every dimension is exact-match, and
 * null grants the whole dimension. */
export interface ArchiveFilter {
	readonly source: string | null;
	readonly generation: string | null;
	readonly kind: "standing" | "line" | null;
	readonly conversationKind: ArchiveConversationKind | null;
	readonly directory: string | null;
	readonly conversation: string | null;
	/** SHA-256 hex of retained attachment bytes, or null for any digest. */
	readonly digest: string | null;
}

export const ARCHIVE_SHARE_KINDS = ["direct", "room", "standing"] as const;
/** A share the archive keeps until someone revokes it. */
export interface ArchiveDurableShareView {
	readonly id: string;
	readonly label: string;
	readonly filter: ArchiveFilter;
	readonly sturdyref: string;
}
