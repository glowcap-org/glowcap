// A room's comparison-only identity for one posting seat.
export function isRoomAuthor(value: unknown): value is string {
	return typeof value === "string" && /^(?!00)[0-9a-f]{32}$/.test(value);
}
