import type { DmConv, DmLine } from "../../state/chat/conversation.ts";
import type { DirectIntent } from "../model.ts";

/** Apply the saved name and line of a direct conversation only when they have changed.
 *
 * Committed intent can reopen this exact peer's saved presentation.
 * Notifications cannot. Send authority and the installed callback must both be
 * held before the composer becomes live. */
export function changedDirectPresentation(conversation: DmConv, row: DirectIntent): DmConv | null {
	const stands = row.closed ? "closed" : row.access != null && row.inbox != null ? "live" : "introducing";
	const nick = row.introduction?.nick ?? conversation.nick;
	const line = nextLine(conversation.line, stands);
	return line === conversation.line && nick === conversation.nick ? null : { ...conversation, nick, line };
}

function nextLine(line: DmLine, stands: "closed" | "live" | "introducing"): DmLine {
	if (line.state === "uncertain" && stands !== "closed") {
		return line.saved === stands ? line : { ...line, saved: stands };
	}
	return line.state === stands ? line : { state: stands };
}
