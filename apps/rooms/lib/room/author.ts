// A room's comparison-only identity for a member's seat. A proved peer keeps
// it under one nickname for as long as the room stays open.
export function isRoomAuthor(value: unknown): value is string {
	return typeof value === "string" && /^(?!00)[0-9a-f]{32}$/.test(value);
}
