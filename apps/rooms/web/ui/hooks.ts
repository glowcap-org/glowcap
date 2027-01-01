// React bindings for the page projection and browser media facts.

import { invariant } from "../../lib/invariant.ts";
import { createContext, useCallback, useContext, useEffect, useSyncExternalStore } from "react";
import { useStore } from "zustand";
import { useShallow } from "zustand/react/shallow";
import {
	listedRoomsOn,
	NO_MEMBERS,
	type PageProjection,
	type RoomPlace,
	roomPlace,
	type RoomsServerView,
	serverOrAsk,
	sessionPermits,
	type State,
} from "./store.ts";
import { serverAskFor } from "../../lib/text/session.ts";
import type { RoomsPermission } from "../../lib/session_content_data.ts";
import type { Conv, Standing } from "./rooms/conversation.ts";
import type { DirView } from "./rooms/directory.ts";

/** The subscription of a store that is absent or never changes. */
export const noSubscription = () => () => {};

export const RoomsProjectionContext = createContext<PageProjection | null>(null);

/** The page's presentation, for as long as the page. Every tree the page
 * renders stands in it, including the screen that runs before any session
 * exists, because a refusal met there opens the same error card the
 * app opens. `createScreen` in `app/start/screen.tsx` is where it goes on. */
export const RoomsProjectionProvider = RoomsProjectionContext.Provider;

export function useRoomsProjection(): PageProjection {
	const projection = useContext(RoomsProjectionContext);
	if (projection == null) {
		invariant(false, "rooms: the page projection was requested outside its provider");
	}
	return projection;
}

/** A control's gate before an act that needs a Rooms server:
 * `store.serverOrAsk`, bound to the page. A control calls it first, saying
 * what it needs a server for, and stops when it answers null, because the
 * page is asking for the server instead. */
export function useServerGate(): (need: string, resume?: () => string | null) => RoomsServerView | null {
	const projection = useRoomsProjection();
	return useCallback(
		(need: string, resume: () => string | null = () => null) => serverOrAsk(projection, serverAskFor(need), resume),
		[projection],
	);
}

/** Subscribe a component to the projection it renders. The selector result is
 * compared by identity, so aggregate selectors use Zustand's `useShallow` and
 * leaf selectors return the retained map, row, or primitive directly. */
export function useRoomsState<T>(selector: (state: Readonly<State>) => T): T {
	return useStore(useRoomsProjection().api, selector);
}

/** Whether this browser's access to a shared session is paused.
 *
 * A view held at nothing is answered with no session at all, so several
 * surfaces are empty at once for one reason and each has to say which emptiness
 * this is rather than offer the act it usually suggests. They ask here so the
 * reading is made once.
 */
export function useSessionPaused(): boolean {
	return useRoomsState((state) => state.managedAccess.status !== "active");
}
/** Whether this session's link allows `permission`. A control asks here
 * itself, and the session refuses the act whatever the page draws. */
export function useSessionPermission(permission: RoomsPermission): boolean {
	return useRoomsState((state) => sessionPermits(state, permission));
}

/** The listed rooms this tab holds on `conv`'s directory, by name: what
 * `/link <room>` completes. */
export function useListedRoomsOn(conv: Conv | null): readonly string[] {
	return useRoomsState(
		useShallow((state) => conv == null ? [] : listedRoomsOn(state.convs, conv.dir).map((room) => room.id)),
	);
}

/** Who is in this room. Subscribes here, not at the page root, so a join or
 * away word does not rebuild the shell. */
export function useConversationMembers(key: string | null): ReadonlyMap<string, Standing> {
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

// One list per distinct query, shared by every caller. Built lazily and never
// replaced, so two components asking the same question subscribe to one object.
const lists = new Map<string, MediaQueryList>();
function listFor(query: string): MediaQueryList {
	let list = lists.get(query);
	if (!list) lists.set(query, list = matchMedia(query));
	return list;
}

/** Whether a media query matches, kept current. Private: the exported hooks
 * below name the two questions this page asks, so no caller can pass a
 * query that changes between renders, which this would silently ignore. */
function useMediaQuery(query: string): boolean {
	const listen = useCallback((onChange: () => void) => {
		const list = listFor(query);
		list.addEventListener("change", onChange);
		return () => list.removeEventListener("change", onChange);
	}, [query]);
	return useSyncExternalStore(listen, () => listFor(query).matches, () => false);
}

/** Whether the pointer cannot hold a modifier, which decides whether Return
 * sends or inserts a newline. Layout is not this question and is not asked here:
 * it is `state.mobile`, because the store's own verbs depend on it. */
export function useCoarsePointer(): boolean {
	return useMediaQuery("(pointer: coarse)");
}

/** Put something away when a click lands outside it.
 *
 * `within` is a selector naming the thing and whatever opens it, and it is
 * containment rather than identity: the click usually lands on an
 * icon *inside* the toggle, so testing the target itself would close the panel
 * in the same click that opened it. */
export function useDismissOnClickOutside(
	open: boolean,
	within: string,
	close: () => void,
): void {
	useEffect(() => {
		if (!open) return;
		const dismiss = (e: MouseEvent) => {
			// Asked of the path the press was dispatched along, not of where its
			// target sits now. A handler that runs before this one can re-render
			// the pressed element out of the document, which a toggle swapping
			// its own icon does every time it is pressed, and a detached node has
			// no ancestors left to find. Reading its `closest` therefore called
			// such a press an outside one and dismissed whatever was open, which
			// is the opposite of what pressing a control inside means.
			const path = e.composedPath();
			const inside = path.some((node) => {
				if (!(node instanceof Element)) return false;
				if (node.matches(within)) return true;
				// A menu is drawn at the end of the document so that scrolling to
				// one of its rows cannot scroll the surface it belongs to out from
				// under it. That takes it off the path a press travels, so it
				// carries the name of what it belongs to and stands for it here.
				// Without this every such menu reads as somewhere else, and
				// pressing a row puts away the panel the row was acting on.
				const owner = node instanceof HTMLElement ? node.dataset.menuIn : undefined;
				return owner !== undefined && document.getElementById(owner)?.closest(within) != null;
			});
			if (!inside) close();
		};
		document.addEventListener("click", dismiss);
		return () => document.removeEventListener("click", dismiss);
	}, [open, within, close]);
}

/** Mirror whether this tab is being looked at into the page's projection.
 *
 * Whether the tab is being looked at is a document fact, and the store holds it
 * as a field with one writer. That writer is here: this module is the seam
 * between the browser and the store, so the store itself never reads the page.
 * The first call syncs a tab that was opened in the background, and costs
 * nothing when it was not. */
export function bindTabVisibility(projection: PageProjection): () => void {
	projection.noteVisibility(!document.hidden);
	const onChange = () => projection.noteVisibility(!document.hidden);
	// A page restored from the back-forward cache never reported being hidden.
	const onShow = (event: PageTransitionEvent) => {
		if (event.persisted) projection.noteReturn();
	};
	document.addEventListener("visibilitychange", onChange);
	addEventListener("pageshow", onShow);
	return () => {
		document.removeEventListener("visibilitychange", onChange);
		removeEventListener("pageshow", onShow);
	};
}

/** Mirror whether the device reports a network into the page's projection. */
export function bindNetwork(projection: PageProjection): () => void {
	projection.noteOnline(navigator.onLine);
	const online = () => projection.noteOnline(true);
	const offline = () => projection.noteOnline(false);
	addEventListener("online", online);
	addEventListener("offline", offline);
	return () => {
		removeEventListener("online", online);
		removeEventListener("offline", offline);
	};
}
