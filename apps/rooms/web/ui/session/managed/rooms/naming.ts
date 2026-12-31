// The name a directory knows its reader by, asked for where an act needs it. A
// directory admits nobody to a direct message without one, and a room lets them
// watch and not post. The name can be missing long after the directory was
// joined: given back, or refused. So the act waits here while the page asks, and
// goes on by itself.
import { roomsErrorIn } from "../../../../../lib/error_codes.ts";
import { failureSaid } from "../../../../../lib/text/failure.ts";
import type { DirId } from "../../../rooms/directory.ts";
import { refusedName } from "../../../rooms/refused_name.ts";
import { askName } from "../../../store/chrome.ts";
import type { PageProjection } from "../../../store/projection.ts";
import { directoryName } from "../../../content/text.ts";
import type { ConversationOpening } from "./openings.ts";
import type { ManagedRoomsSession } from "../session.ts";
import { directoryById } from "../conversation_lookup.ts";

/** What an act says as it asks: why it needs a name in the directory `where`
 * names, and the act itself. */
export interface NameFor {
	lead(where: string): string;
	readonly act: string;
	/** What stopped the act the last time, when a refusal did. */
	readonly stopped?: string;
}

/** Why directory `id` needs a name from its reader: what it said of the last
 * one, or empty for none given. Null when it needs nothing. */
function nameWanted(session: ManagedRoomsSession, id: DirId, stopped?: string): string | null {
	const row = directoryById(session.current, id);
	if (row == null) return null;
	if (row.nick === "") return "";
	const refused = refusedName(roomsErrorIn(session.actions.registrationFailure(id))?.code ?? stopped);
	return refused == null ? null : failureSaid(refused);
}

/** Settles once directory `id` has a name for its reader, asking for one when
 * it has none. Answers whether it has. */
export async function named(
	projection: PageProjection,
	session: ManagedRoomsSession,
	id: DirId,
	{ lead, act, stopped }: NameFor,
	signal?: AbortSignal,
): Promise<boolean> {
	const why = nameWanted(session, id, stopped);
	if (why == null) return true;
	const where = directoryName(id, projection.get().homeDirectory);
	return await askName(projection, { directory: id, lead: lead(where), act, why }, signal);
}

/** Wait for the name `opening` needs in directory `id`. A reader who puts the
 * question away has given the opening up. */
export async function openingNamed(
	projection: PageProjection,
	session: ManagedRoomsSession,
	id: DirId,
	asks: NameFor,
	opening: ConversationOpening,
): Promise<void> {
	if (!await named(projection, session, id, asks, opening.signal)) opening.abort();
	opening.signal.throwIfAborted();
}
