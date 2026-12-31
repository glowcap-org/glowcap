// The operator link a saved bot row holds, read as its row draws. Only
// Settings shows it, so a conversation's card opens without this.
import { useCallback } from "react";
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import type { ManagedRoomsSession } from "../session/managed/session.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { coordinate } from "../session/managed/model.ts";
import { type SessionFact, useSessionFact } from "../rooms/session_fact.ts";

/** The operator link the bot row `id` holds, or null while the session has
 * no such row or this view may not show links. */
async function botBearer(session: ManagedRoomsSession, id: string): Promise<string | null> {
	const row = session.current?.intent.bots?.find((bot) => bot.id === id);
	if (row == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("botOperator", row.link)));
}

/** The operator link a saved bot row holds. */
export function useBotBearer(id: string): SessionFact {
	const session = useManagedSession();
	const load = useCallback(() => botBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.bots?.find((row) => row.id === id)?.link,
		managedText.capabilityExport,
	);
}
