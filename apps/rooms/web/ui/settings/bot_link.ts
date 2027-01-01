// The operator link a saved bot row holds, read as its row draws. Only
// Settings shows it, so a conversation's card opens without this.
import { useCallback } from "react";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import type { RoomsSession } from "../session/session.ts";
import { useSession } from "../session/context.tsx";
import { coordinate } from "../session/model.ts";
import { type SessionFact, useSessionFact } from "../rooms/session_fact.ts";

/** The operator link the bot row `id` holds, or null while the session has
 * no such row or this view may not show links. */
async function botBearer(session: RoomsSession, id: string): Promise<string | null> {
	const row = session.current?.intent.bots?.find((bot) => bot.id === id);
	if (row == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("botOperator", row.link)));
}

/** The operator link a saved bot row holds. */
export function useBotBearer(id: string): SessionFact {
	const session = useSession();
	const load = useCallback(() => botBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.bots?.find((row) => row.id === id)?.link,
		sessionNotices.capabilityExport,
	);
}
