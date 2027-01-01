// Going into a room this session already holds, however the reader asked: its
// Join press, its name typed again, its link pasted again, or its listing on
// another directory. The session keeps the seat it has until the next one is
// granted, so a watcher whose join is refused still watches.
import { dirId } from "../../rust/directory_id.ts";
import { conversationById, directoryById } from "../conversation_lookup.ts";
import type { RoomsSession } from "../session.ts";
import type { RoomIntent, WorkspaceSnapshot } from "../model.ts";
import type { ConversationOpening } from "./openings.ts";
import { listedRoom } from "./named_room.ts";
import { openingNamed } from "./naming.ts";
import type { RoomConv } from "../../state/chat/conversation.ts";
import { convByPersistId, roomEntranceEnded } from "../../state/all.ts";
import type { RoomsStore } from "../../state/store.ts";
import { roomCalled } from "../../content/text.ts";
import { joinJoinRoom, nameToJoin } from "../../../../lib/text/join.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";

/** The row of the room `id`, which `snapshot` still holds. */
export function heldRoom(snapshot: WorkspaceSnapshot | null, id: string | undefined): RoomIntent {
	const row = conversationById(snapshot, id);
	if (row?.kind !== "room") throw new LocalRefusal("room-gone");
	return row;
}

function shownRoom(store: RoomsStore, id: string): RoomConv | null {
	const view = convByPersistId(store, id);
	return view?.type === "room" ? view : null;
}

/** Whether this session has a seat in the room of `row`, to watch it or on its
 * roster. */
export function isSeated(store: RoomsStore, row: RoomIntent): boolean {
	return row.seat != null && shownRoom(store, row.id)?.membership.state === "joined";
}

/** Whether this session is in the room of `row` as the reader asks to be, on
 * its roster or `watching` it. */
function isIn(store: RoomsStore, row: RoomIntent, watching: boolean): boolean {
	return isSeated(store, row) && (row.watching === true) === watching;
}

/** What `row` asks for once its reader wants to watch it, or to be on its
 * roster. A row that watches from a seat keeps it while it asks, and goes back
 * to watching if that seat is lost first, as `Room::ask_in` has it. */
export function asking(row: RoomIntent, watching: boolean): RoomIntent["reconnect"] {
	if (watching) return "watching";
	const watches = row.reconnect === "watching" || row.reconnect === "joining";
	return watches && row.seat != null ? "joining" : "requested";
}

/** Go into the held room `id`, on its roster under the name its directory has
 * for its reader, or `watching`. */
export async function goInto(
	store: RoomsStore,
	session: RoomsSession,
	id: string,
	watching = false,
): Promise<void> {
	const row = heldRoom(session.current, id);
	const wanted = asking(row, watching);
	// A row that asks for the other way in is being changed over, so it is
	// asked again whatever seat it holds.
	if (row.reconnect === wanted && isIn(store, row, watching)) return;
	const view = shownRoom(store, id);
	// A revoked link or a spent invitation admits nobody again, so the room is
	// entered through the directory's listing of the name.
	if (view != null && roomEntranceEnded(view)) return await enterListed(session, row, watching);
	// The session reports a retried join as under way, which takes down what
	// the last try said.
	if (row.reconnect === wanted) return await session.requests.retryMembership(id);
	const snapshot = await session.candidateBeforeSending();
	const next = heldRoom(snapshot, id);
	next.reconnect = asking(next, watching);
	await session.requests.replace(snapshot);
}

/** Enter `selected` through its directory's one open listing of its name, in
 * place of the entrance its row holds. */
async function enterListed(
	session: RoomsSession,
	selected: RoomIntent,
	watching: boolean,
): Promise<void> {
	const entry = await listedRoom(session, selected.directory, selected.name);
	if (entry?.offers == null) throw new LocalRefusal("needs-invitation");
	const snapshot = await session.candidateBeforeSending();
	const row = heldRoom(snapshot, selected.id);
	const directory = directoryById(snapshot, row.directory);
	if (directory == null) throw new LocalRefusal("directory-gone");
	row.access = null;
	delete row.accepted;
	row.publicEntry = { access: directory.access };
	row.publication = entry.id;
	row.reconnect = asking(row, watching);
	await session.requests.replace(snapshot);
}

/** Open the held room `id` on its roster, first asking for a name where its own
 * directory has none for the reader. Answers whether it was on it already. */
export async function openJoined(
	store: RoomsStore,
	session: RoomsSession,
	id: string,
	opening: ConversationOpening,
): Promise<boolean> {
	const row = heldRoom(session.current, id);
	const already = isIn(store, row, false);
	if (!already) {
		const called = roomCalled(row.name, shownRoom(store, id)?.held === true);
		await openingNamed(
			store,
			session,
			dirId(row.directory),
			{ lead: nameToJoin(called), act: joinJoinRoom },
			opening,
		);
		await goInto(store, session, id);
	}
	await opening.select(id);
	return already;
}
