// Entering a room by its name on a directory: the saved entrance, the listed
// room, or a new one, in that order.
import { conversationById } from "./conversation_lookup.ts";
import type { ConversationOpening } from "./openings.ts";
import { mayHaveCommitted, ResultExpired } from "./operation.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { ConversationIntent } from "./model.ts";
import type { DirId } from "../../directory.ts";
import type { RoomPolicy } from "../../room_policy.ts";
import {
	dropRefusedJoin,
	keepRefusedJoin,
	refusedAgain,
	type RefusedJoin,
	rememberJoinRefusal,
} from "../../admission_feedback.ts";
import { asksPrivate } from "../../joining.ts";
import type { PageProjection } from "../../store/projection.ts";
import type { RoomInfo } from "../../../../lib/directory_publications.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { ROOM_EXISTS, roomsErrorIn } from "../../../../lib/error_codes.ts";

/** Make the room `name` and open it. A failure says how far it got: one whose
 * making may have gone through, and one that was made and did not open, are
 * refusals that `retryCannotHelp` tells apart from a room never made. */
export async function openNewRoom(
	session: ManagedRoomsSession,
	id: DirId,
	name: string,
	policy: RoomPolicy,
	opening: ConversationOpening,
): Promise<void> {
	let room: string;
	try {
		room = await session.actions.createRoom(id, name, policy, opening);
	} catch (error) {
		if (error instanceof ResultExpired) throw new LocalRefusal("room-made", { cause: error });
		if (mayHaveCommitted(error)) throw new LocalRefusal("room-unconfirmed", { cause: error });
		throw error;
	}
	try {
		await opening.select(room);
	} catch (error) {
		// Given up between the two, the opening leaves the room itself.
		opening.signal.throwIfAborted();
		throw new LocalRefusal("room-made", { cause: error });
	}
}

/** Whether asking again for the room `error` kept from opening is no way to
 * it: the name is taken, or a `secret` room exists, or may, and asking could
 * make a second one. */
export function retryCannotHelp(secret: boolean, error: unknown): boolean {
	return roomsErrorIn(error)?.code === ROOM_EXISTS ||
		secret && (LocalRefusal.is(error, "room-made") || LocalRefusal.is(error, "room-unconfirmed"));
}

/** File a refused join with `text`, the reason as the page explains it. A room
 * to make is kept to retry whatever refused it, unless asking again is no way
 * to it. A join by name or link is kept by the wait it met. */
export function fileRefused(
	projection: PageProjection,
	{ directory, room, asked, text }: Omit<RefusedJoin, "heldNick">,
	error: unknown,
): void {
	const making = asked != null && "policy" in asked;
	const secret = asked != null && (making ? asked.policy.visibility === "secret" : asksPrivate(asked.destination));
	if (retryCannotHelp(secret, error)) return dropRefusedJoin(projection, directory, room);
	if (rememberJoinRefusal(projection, directory, room, error, asked)) return;
	(making ? keepRefusedJoin : refusedAgain)(projection, { directory, room, asked, text });
}

/** Go from watching the room `id` to being joined under the name its directory
 * has for its reader (`requested`), or back to watching it. The session keeps
 * the seat it has until the next one is taken. */
export async function takePart(
	session: ManagedRoomsSession,
	id: string,
	reconnect: "requested" | "watching",
): Promise<void> {
	// Opening a room it already takes part in changes nothing here.
	const held = conversationById(session.current, id);
	const watching = held?.kind === "room" && held.reconnect === "watching";
	if (watching === (reconnect === "watching")) return;
	const snapshot = await session.candidateBeforeSending();
	const row = conversationById(snapshot, id);
	if (row?.kind !== "room") throw new LocalRefusal("room-gone");
	row.reconnect = reconnect;
	await session.actions.replace(snapshot);
}

/** The conversation this session holds its own entrance to under `name`, or
 * null. A created or imported entrance names exact held authority, so opening
 * it asks its directory nothing, and public discovery cannot replace it.
 * Public memberships match their exact publication instead, rather than
 * following a reused display name. */
export function savedRoom(session: ManagedRoomsSession, id: DirId, name: string): string | null {
	const saved = (session.current?.intent.conversations ?? []).filter((row) =>
		row.kind === "room" && row.directory === id && row.name === name &&
		row.publication == null && row.access != null
	);
	if (saved.length > 1) throw new LocalRefusal("several-saved");
	return saved[0]?.id ?? null;
}

/** The one room its directory lists under `name`, or undefined. The listing is
 * read in the link's request, so a connection lost under it is the link's. */
export async function listedRoom(
	session: ManagedRoomsSession,
	directory: string,
	name: string,
	signal?: AbortSignal,
): Promise<RoomInfo | undefined> {
	const matches = await session.request(async (workspace): Promise<RoomInfo[]> => {
		const reader = await workspace.directoryReader(directory);
		try {
			signal?.throwIfAborted();
			return await reader.namedRooms(name);
		} finally {
			reader.free();
		}
	});
	signal?.throwIfAborted();
	if (matches.length > 1) throw new LocalRefusal("name-ambiguous");
	return matches[0];
}

/** Enter the room `name` its directory lists, making it when nobody has. Settles only
 * once a room is selected: one given up on the way throws what aborted it, so a
 * caller never takes it for a join that landed.
 *
 * A directory can list a room another one holds. `peered` says whether a held
 * conversation may have come in that way, and `already` hears of the conversation that
 * is in the listed room under another name, which opens in place of a second. */
export async function enterNamedRoom(
	session: ManagedRoomsSession,
	id: DirId,
	name: string,
	policy: RoomPolicy,
	opening: ConversationOpening,
	{ watch, named, peered, already }: {
		/** Enter a listed room to watch it, which takes no name. */
		watch: boolean;
		/** Asks for the name that joining or making a room takes. Null makes no
		 * room. */
		named: (() => Promise<void>) | null;
		peered: (row: ConversationIntent) => boolean;
		already: (id: string) => void;
	},
): Promise<void> {
	const signal = opening.signal;
	const selected = (id: string) => opening.select(id);
	const directory = () => session.current?.intent.directories.find((row) => row.id === id);
	const refused = () => watch && session.actions.registrationFailure(id) != null;
	// Naming a room is the first act on a directory this tab holds, so the
	// field is offered while the directory is still connecting or, after a
	// reload, reconnecting. A read through a session that is still opening
	// answers broken, so wait for the registration `reach` waits for. A name the
	// directory refused keeps nobody from watching.
	const registered = async () => {
		const row = directory();
		if (row == null || row.nick === "" || refused()) return;
		await session.directoryRegistered(row, signal).catch((error) => {
			if (!refused()) throw error;
		});
	};
	if (!watch) await named?.();
	await registered();
	signal.throwIfAborted();
	// New public selections read through held directory authority. A delayed
	// discovery projection cannot establish absence or select a publication.
	const original = directory();
	const read = async () => {
		const listed = await listedRoom(session, id, name, signal);
		const snapshot = await session.readBeforeSending();
		signal.throwIfAborted();
		const current = snapshot.intent.directories.find((row) => row.id === id);
		if (original == null || current?.access !== original.access || current.source !== original.source) {
			throw new LocalRefusal("directory-changed");
		}
		return { listed, snapshot };
	};
	let found = await read();
	if (found.listed == null) {
		if (named == null) throw new LocalRefusal("room-not-made");
		if (watch) {
			await named();
			await registered();
		}
		try {
			return await openNewRoom(session, id, name, policy, opening);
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
	if (held?.kind === "room") {
		if (!watch) await takePart(session, held.id, "requested");
		return await selected(held.id);
	}
	if (listed.offers == null) throw new LocalRefusal("needs-invitation");
	if (listed.kind === "foreign" || snapshot.intent.conversations.some(peered)) {
		const standing = await session.request((workspace) => workspace.standingInListed(id, listed.id));
		if (standing != null) {
			await selected(standing);
			return already(standing);
		}
	}
	await selected(
		await session.actions.publicRoom(id, listed.name, listed.id, watch ? "watching" : "requested", opening),
	);
}
