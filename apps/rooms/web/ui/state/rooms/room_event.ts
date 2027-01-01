// Presentation classification for structured room events.

/** Whether a line says anything: it has text or carries a file. A line posted
 * with links alone has not, until a said event gives it words. */
export function hasWords(text: string, attachments: readonly unknown[]): boolean {
	return text !== "" || attachments.length !== 0;
}

/** Whether a room line is state and nothing to read: a line with no words,
 * files, or change of its own. Whatever it carries still folds in, such as a
 * bridge's seat, an introduction, a forgotten offline name, or what the room
 * carries, and the member list and the conversation draw it. Only the log is
 * spared a blank system line. A line that names a line already posted (a
 * withdrawal is empty too) is a line. */
export function isStateOnlyRoomEvent(
	text: string,
	attachments: readonly unknown[],
	change: string | null | undefined,
): boolean {
	return !hasWords(text, attachments) && change == null;
}
