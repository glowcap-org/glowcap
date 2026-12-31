// The lenient way into a room, a CLI convenience that is not part of the OCapN
// layer.
//
// The wire and the `Directory` wrapper stay strict: `open` errors if the room
// exists, and `enter` errors if it does not. That distinction is the capability
// lesson, and a programmatic caller wants it. A person at a terminal (or a
// browser tab) wants to "be in `general`" without first knowing whether anyone
// has opened it. So the apps reach a room through `enterOrOpen`: try `enter`,
// fall back to `open`, and on a creation race fall back to `enter` once more.
// This leniency lives here, in the app layer, on top of the strict
// `Directory`, and never inside it.

import type { Directory } from "./room/client.ts";
import { type Ref, VowBroken } from "@glowcap/runtime";
import { NO_ROOM_MANAGERS, NO_SUCH_ROOM, ROOM_EXISTS, RoomsError, roomsErrorIn } from "../error_codes.ts";

/** Read protocol codes only from wire breaks or explicit local Loam refusals. */
export function roomsErrorOf(err: unknown): RoomsError | null {
	if (err instanceof VowBroken) {
		const message = err.applicationMessage();
		return message == null ? null : RoomsError.from(message);
	}
	return roomsErrorIn(err);
}

/** Get a reference to `name` on `dir`, opening the room if it does not exist
 * yet. Composes the directory's strict `enter`/`open`. The leniency is here. */
export async function enterOrOpen(dir: Directory, name: string): Promise<Ref> {
	try {
		return await dir.enter(name);
	} catch (err) {
		if (roomsErrorOf(err)?.code !== NO_SUCH_ROOM) throw err;
	}
	try {
		return (await dir.openManaged(name)).room;
	} catch (err) {
		const code = roomsErrorOf(err)?.code;
		// A directory that publishes no room managers still opens rooms. The plain
		// open races as the managed one does, so it loses the same way:
		// somebody else's room is one to enter, not an error.
		if (code === NO_ROOM_MANAGERS) {
			try {
				return await dir.open(name);
			} catch (raced) {
				if (roomsErrorOf(raced)?.code !== ROOM_EXISTS) throw raced;
				return await dir.enter(name);
			}
		}
		if (code !== ROOM_EXISTS) throw err;
		return await dir.enter(name); // lost the race; the room is there now
	}
}
