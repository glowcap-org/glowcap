// An act a member performs in an agent's thread, posted as a line every member
// reads. The bot takes it from the line, so posting it is the whole gesture.
import { encodeAct, type LineAct } from "../../../../../lib/room/thread_line.ts";
import { LocalRefusal } from "../../../../../lib/text/failure.ts";
import { ResultExpired } from "./operation.ts";
import { type Conv, isSessionConv } from "../../../rooms/conversation.ts";
import type { ManagedRoomsSession } from "../session.ts";

/** Post `act` in `row`, into the thread `thread` names in a room, and into a
 * direct conversation itself. Settles once the line is posted, which it was
 * when only its result expired, and rejects with what refused it. */
export async function postAct(
	session: ManagedRoomsSession,
	row: Conv | null | undefined,
	thread: string | null,
	act: LineAct,
): Promise<void> {
	if (row == null || !isSessionConv(row)) throw new LocalRefusal("conversation-gone");
	if (row.type === "room" && thread == null) throw new LocalRefusal("thread-not-open");
	const conversation = row.persistId;
	const operation = crypto.randomUUID();
	const posted = session.press(
		operation,
		({ command }) =>
			command(
				"say",
				[conversation, "", "[]", "", encodeAct(act), thread == null ? "" : `in:${thread}`],
				operation,
			),
		async (command, after) => {
			await session.actions.acquireLine(conversation, command, after);
		},
	);
	// An expired result says the act went through, so the control must not
	// offer it again as if it were refused.
	await posted.catch((error) => {
		if (!(error instanceof ResultExpired)) throw error;
	});
}
