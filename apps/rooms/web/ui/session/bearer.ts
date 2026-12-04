// Recipes come from the session selected custody under ShareCustody admission.
// Presentation tokens identify local fields. They are never publication names.
import { conversationById } from "./managed/conversation_lookup.ts";
import type { RoomConv } from "../conversation.ts";
import type { ManagedRoomsSession } from "./managed/session.ts";
import { coordinate } from "./managed/model.ts";

/** The three bearer strings a room row can stand for. */
export type RoomBearerKind = "link" | "manager" | "steward";

/** The bearer string behind one of a room's authority tokens, or null while
 * the session holds none or has no snapshot yet. */
export async function roomBearer(
	session: ManagedRoomsSession,
	conv: RoomConv,
	kind: RoomBearerKind,
): Promise<string | null> {
	const row = conversationById(session.current, conv.persistId);
	if (row?.kind !== "room" || !session.permits("shareCustody")) return null;
	const key = kind === "link" ? row.access : kind === "manager" ? row.control : row.moderator;
	if (key == null) return null;
	const held = coordinate(kind === "manager" ? "roomControl" : "roomAccess", key);
	return await session.request((workspace) => workspace.custodyRecipe(held));
}

/** The operator link the bot row `id` holds, or null while the session has
 * no such row or this view may not show links. */
export async function botBearer(session: ManagedRoomsSession, id: string): Promise<string | null> {
	const row = session.current?.intent.bots?.find((bot) => bot.id === id);
	if (row == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("botOperator", row.link)));
}

/** The link a lasting archive share was offered as, or null while the
 * session has no such share or the offer is a live one with no link. */
export async function archiveShareBearer(session: ManagedRoomsSession, id: string): Promise<string | null> {
	const share = session.current?.intent.archiveShares?.find((row) => row.id === id);
	if (share == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("archiveAccess", share.access)));
}
