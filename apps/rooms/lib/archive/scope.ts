// The scope of a member's archive share.
//
// Every dimension is exact-match. Null grants the whole dimension.

export type ArchiveConversationKind = "room" | "direct";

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
