// How a component reads the page's state.

import { invariant } from "../../../lib/invariant.ts";
import { createContext, useCallback, useContext, useMemo } from "react";
import { useStore } from "zustand";
import {
	listedRoomsOn,
	NO_MEMBERS,
	type RoomPlace,
	roomPlace,
	type RoomsServerView,
	type RoomsStore,
	serverOrAsk,
	sessionPermits,
	type State,
	unreadTotal,
} from "./all.ts";
import { serverAskFor } from "../../../lib/text/session.ts";
import type { RoomsPermission } from "../../../lib/generated/session_content_data.ts";
import { awayByPeer, awayOf, type Conv } from "./chat/conversation.ts";
import type { RoomRoster } from "../../../lib/room/presence.ts";
import type { DirView } from "./rooms/directory.ts";

export const RoomsStoreContext = createContext<RoomsStore | null>(null);

/** The page's presentation, for as long as the page. Every tree the page
 * renders stands in it, including the screen that runs before any session
 * exists, because a refusal met there opens the same error card the
 * app opens. `createScreen` in `app/start/screen.tsx` is where it goes on. */
export const RoomsStoreProvider = RoomsStoreContext.Provider;

export function useRoomsStore(): RoomsStore {
	const store = useContext(RoomsStoreContext);
	if (store == null) {
		invariant(false, "rooms: the store was read outside its provider");
	}
	return store;
}

/** A control's gate before an act that needs a Rooms server:
 * `store.serverOrAsk`, bound to the page. A control calls it first, saying
 * what it needs a server for, and stops when it answers null, because the
 * page is asking for the server instead. */
export function useServerGate(): (need: string, resume?: () => string | null) => RoomsServerView | null {
	const store = useRoomsStore();
	return useCallback(
		(need: string, resume: () => string | null = () => null) => serverOrAsk(store, serverAskFor(need), resume),
		[store],
	);
}

/** Subscribe a component to the state it renders. The selector result is
 * compared by identity, so aggregate selectors use Zustand's `useShallow` and
 * leaf selectors return the retained map, row, or primitive directly. */
export function useRoomsState<T>(selector: (state: Readonly<State>) => T): T {
	return useStore(useRoomsStore().api, selector);
}

/** The tab title and the rail count unread lines only when their map changes. */
const totals = new WeakMap<State["unreads"], number>();
function total(state: Readonly<State>): number {
	const held = totals.get(state.unreads);
	if (held !== undefined) return held;
	const count = unreadTotal(state);
	totals.set(state.unreads, count);
	return count;
}
export function useUnreadTotal(): number {
	return useRoomsState(total);
}

/** Whether this browser's access to a shared session is paused.
 *
 * A view held at nothing is answered with no session at all, so several
 * surfaces are empty at once for one reason and each has to say which emptiness
 * this is rather than offer the act it usually suggests. They ask here so the
 * reading is made once.
 */
export function useSessionPaused(): boolean {
	return useRoomsState((state) => state.access.status !== "active");
}
/** Whether this session's link allows `permission`. A control asks here
 * itself, and the session refuses the act whatever the page draws. */
export function useSessionPermission(permission: RoomsPermission): boolean {
	return useRoomsState((state) => sessionPermits(state, permission));
}

/** The listed rooms this tab holds on `conv`'s directory, by name: what
 * `/link <room>` completes. */
export function useListedRoomsOn(conv: Conv | null): readonly string[] {
	const dir = conv?.dir;
	const convs = useRoomsState((state) => dir == null ? null : state.convs);
	return useMemo(
		() => convs == null || dir == null ? [] : listedRoomsOn(convs, dir).map((room) => room.id),
		[convs, dir],
	);
}

/** Only a change to this peer's away message needs to redraw its readers. */
export function usePeerAway(conv: Conv | null | undefined): string | null {
	return useRoomsState((state) =>
		conv?.type === "dm" ? awayOf(awayByPeer(state.convs, state.members), conv.dir, conv.id) : null
	);
}

/** Who is in this room. Subscribes here, not at the page root, so a join or
 * away word does not rebuild the shell. */
export function useConversationMembers(key: string | null): RoomRoster {
	return useRoomsState((state) => key == null ? NO_MEMBERS : state.members.get(key) ?? NO_MEMBERS);
}

/** The directory `conv` is on, or null when this tab does not hold it. Who the
 * reader is there is its grant: two directories may each have granted an
 * `alice`, and they are two people. */
export function useConversationDirectory(conv: Conv | null): DirView | null {
	return useRoomsState((state) => conv == null ? null : state.dirs.get(conv.dir) ?? null);
}

/** Where the reader stands in this room, or null for any other conversation. */
export function useRoomPlace(conv: Conv | null): RoomPlace | null {
	return useRoomsState((state) => conv?.type === "room" ? roomPlace(state, conv) : null);
}
