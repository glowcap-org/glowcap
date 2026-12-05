// What the agent session chips beside a conversation's send say of
// themselves. Only the chips, which load on demand, import it, so these words
// stay off the returning page. The words the page around them shares are in
// `live.ts`.

/** What a chip that opens an agent's session says it is, from the parts it shows. */
export const liveSessionOpenName = (parts: readonly string[]) => `${parts.join(", ")}. Opens the session.`;
/** What a chip says it is while its session's turn waits on this reader,
 * whose press opens that turn's record to answer it. */
export const liveSessionAnswerName = (parts: readonly string[]) =>
	`${parts.join(", ")}. Opens the full record to answer.`;
/** The count at the end of the row of chips, of the sessions it has no room
 * for, or of every session when the row draws none. */
export const liveSessionsMore = (count: number, among: boolean) => among ? `+${count}` : `${count}`;
/** What a screen reader calls the menu of every session that count opens. */
export const liveSessionsAll = "Every agent session";
