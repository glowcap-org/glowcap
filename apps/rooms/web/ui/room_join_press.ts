// One room's join press, shared by the composer's send slot and the room
// card. Both read the session's busy rows (`membershipBusy`), so a press in
// either place, on any page, or before a reload shows as busy in all of them
// until the session answers it. A retry of a failing join and a new link or
// entry by name are each answered once the row's membership settles, so the
// press goes straight from waiting on the answer to the room joined, or to
// the failure that answer holds. A press that goes away stops waiting and
// leaves the join running.
import { useEffect, useMemo } from "react";
import type { Conv } from "./conversation.ts";
import { useRoomsSession } from "./controller/session.ts";
import { actionRefusal } from "./error_text.ts";
import { useRoomsProjection, useRoomsState } from "./hooks.ts";
import { getConv } from "./store/convs.ts";

export interface RoomJoinPress {
	/** The room waits on a join the person asked for. */
	readonly busy: boolean;
	/** Ask the session to join the room, through `link` when one is given.
	 * Settles with the refusal, or empty once the join settled or the press
	 * went away. Answers null while the room waits on a join already. */
	join(link?: string): Promise<string> | null;
}

/** The join press of room `conv`, or one that does nothing for any other. */
export function useRoomJoinPress(conv: Conv | null): RoomJoinPress {
	const session = useRoomsSession();
	const projection = useRoomsProjection();
	const key = conv?.type === "room" ? conv.key : null;
	const busy = useRoomsState((state) => conv?.type === "room" && state.membershipBusy.has(conv.persistId));
	// Every wait this press began, stopped when the press goes away.
	const stops = useMemo(() => new AbortController(), []);
	useEffect(() => () => stops.abort(), [stops]);
	return {
		busy,
		join: (link) => {
			const row = getConv(projection, key);
			if (key == null || row?.type !== "room") return null;
			if (projection.get().membershipBusy.has(row.persistId)) return null;
			return actionRefusal(() => session.recoverRoom(key, link, stops.signal));
		},
	};
}
