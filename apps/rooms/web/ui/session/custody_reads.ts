// What the page asks the session for at use time rather than keeps: the link
// behind a row, and the path an open direct line takes. A link comes from the
// custody the session selected, under its ShareCustody admission, and the
// token that names a row's field is never a publication name.
import { conversationById } from "./managed/conversation_lookup.ts";
import type { ManagedRoomsSession } from "./managed/session.ts";
import { coordinate } from "./managed/model.ts";

/** The three bearer strings a room row can stand for. */
export type RoomBearerKind = "link" | "manager" | "steward";

/** The bearer string behind one of the authority tokens of the room row `id`,
 * or null while the session holds none or has no snapshot yet. */
export async function roomBearer(
	session: ManagedRoomsSession,
	id: string | undefined,
	kind: RoomBearerKind,
): Promise<string | null> {
	const row = conversationById(session.current, id);
	if (row?.kind !== "room" || !session.permits("shareCustody")) return null;
	const key = kind === "link" ? row.access : kind === "manager" ? row.control : row.moderator;
	if (key == null) return null;
	const held = coordinate(kind === "manager" ? "roomControl" : "roomAccess", key);
	return await session.request((workspace) => workspace.custodyRecipe(held));
}

/** The link a lasting archive share was offered as, or null while the
 * session has no such share or the offer is a live one with no link. */
export async function archiveShareBearer(session: ManagedRoomsSession, id: string): Promise<string | null> {
	const share = session.current?.intent.archiveShares?.find((row) => row.id === id);
	if (share == null || !session.permits("shareCustody")) return null;
	return await session.request((workspace) => workspace.custodyRecipe(coordinate("archiveAccess", share.access)));
}

/** The transport the open direct line `id` runs over, or null while the session
 * holds no installed route for it, the line is closed, or this view may not
 * observe the workspace. It is a fact of the live connection, so a saved copy
 * would outlive what it describes. */
export async function directRoute(session: ManagedRoomsSession, id: string | undefined): Promise<string | null> {
	const row = conversationById(session.current, id);
	if (row?.kind !== "direct" || row.access == null || row.closed || !session.permits("observeWorkspace")) return null;
	const access = coordinate("directAccess", row.access);
	return await session.request((workspace) => workspace.directRoute(access));
}
