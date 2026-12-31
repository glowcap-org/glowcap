// Where this reader stands, at three levels.
//
// One word (empty for here, otherwise why they stepped out) and three places
// it can be said, each falling through to the next:
//
//   the room       what they said in this room alone
//   the directory  what they said on this server, the way IRC means away
//   the reader     what they said everywhere, the answer with no qualifier
//
// A level holds null while it has nothing of its own to say, so setting the
// outermost one moves every room that has not been given a word of its own, and
// a room that has been keeps it. What each level is *for* is in its field's doc.
// This is where the three meet.
//
// The intention, not the standing: what a roster shows is the room's word about
// a member, and this is what makes that word survive a membership. A reconnect
// enters a room as somebody new, and nobody would say it again.

import type { RoomConv } from "../chat/conversation.ts";
import type { DirId } from "../../rust/directory_id.ts";
import type { RoomsStore, State } from "../store.ts";

/** Where this reader stands in one room: the room's own word, or the
 * directory's, or theirs. */
export function standingFor(state: Pick<State, "dirs" | "standing">, conv: RoomConv): string {
	return conv.standing ?? state.dirs.get(conv.dir)?.standing ?? state.standing;
}

/** Where this reader stands on one directory, for a room it has not spoken for
 * itself: the directory's own word, or theirs. */
export function standingOn(store: RoomsStore, dir: DirId): string {
	const s = store.get();
	return s.dirs.get(dir)?.standing ?? s.standing;
}
