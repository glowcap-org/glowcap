// Entering a room by its name on a directory: the saved entrance, the listed
// room, or a new one, in that order.
import type { ConversationOpening } from "./openings.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { DirId } from "../../directory.ts";
import type { RoomPolicy } from "../../room_policy.ts";
import type { RoomInfo } from "../../../../lib/directory_publications.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { ROOM_EXISTS, roomsErrorIn } from "../../../../lib/error_codes.ts";

/** Enter the room `name` on a directory, making it when nobody has. Settles only
 * once a room is selected: one given up on the way throws what aborted it, so a
 * caller never takes it for a join that landed. */
export async function enterNamedRoom(
	session: ManagedRoomsSession,
	id: DirId,
	name: string,
	policy: RoomPolicy,
	opening: ConversationOpening,
): Promise<void> {
	const signal = opening.signal;
	const selected = (id: string) => opening.select(id);
	// A created or imported entrance already names exact held authority. Open
	// that saved conversation; public discovery cannot replace its entrance
	// or require another admission. Public memberships still match their
	// exact publication below, rather than following a reused display name.
	let saved: string | null = null;
	for (const row of session.current?.intent.conversations ?? []) {
		if (
			row.kind !== "room" || row.directory !== id || row.name !== name ||
			row.publication != null || row.access == null
		) continue;
		if (saved != null) {
			throw new LocalRefusal("several-saved");
		}
		saved = row.id;
	}
	if (saved != null) return await selected(saved);
	// New public selections read through held directory authority. A delayed
	// discovery projection cannot establish absence or select a publication.
	const original = session.current?.intent.directories.find((row) => row.id === id);
	// Naming a room is the first act on a directory this tab holds, so the
	// field is offered while the directory is still connecting or, after a
	// reload, reconnecting. A read through a session that is still opening
	// answers broken, so wait for the registration `reach` waits for.
	if (original != null && original.nick !== "") await session.directoryRegistered(original, signal);
	signal.throwIfAborted();
	const read = async () => {
		// The listing is read in the link's request, so a connection lost
		// under it is the link's.
		const matches = await session.request(async (workspace): Promise<RoomInfo[]> => {
			const reader = await workspace.directoryReader(id);
			try {
				signal.throwIfAborted();
				return await reader.namedRooms(name);
			} finally {
				reader.free();
			}
		});
		signal.throwIfAborted();
		const snapshot = await session.readBeforeSending();
		signal.throwIfAborted();
		const current = snapshot.intent.directories.find((row) => row.id === id);
		if (original == null || current?.access !== original.access || current.source !== original.source) {
			throw new LocalRefusal("directory-changed");
		}
		if (matches.length > 1) throw new LocalRefusal("name-ambiguous");
		return { listed: matches[0], snapshot };
	};
	let found = await read();
	if (found.listed == null) {
		try {
			return await selected(await session.actions.createRoom(id, name, policy, opening));
		} catch (error) {
			// Another member opened the name between the read and the create.
			// Somebody else's room is one to enter, not an error, as every
			// Rooms client treats this race; the refused create committed nothing.
			if (roomsErrorIn(error)?.code !== ROOM_EXISTS) throw error;
		}
		found = await read();
		// The room closed again before it could be entered.
		if (found.listed == null) throw new LocalRefusal("room-not-listed");
	}
	const { listed, snapshot } = found;
	const held = snapshot.intent.conversations.find((row) =>
		row.kind === "room" && row.directory === id && row.publication === listed.id
	);
	if (held != null) return await selected(held.id);
	if (listed.offers == null) throw new LocalRefusal("needs-invitation");
	await selected(await session.actions.publicRoom(id, listed.name, listed.id, opening));
}
