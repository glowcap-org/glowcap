// React bindings for the page projection and browser media facts.

import { invariant } from "../../lib/invariant.ts";
import { managedSessionText as managedText } from "../../lib/text/managed_session.ts";
import { createContext, useCallback, useContext, useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { useStore } from "zustand";
import { useShallow } from "zustand/react/shallow";
import { listedRoomsOn, NO_MEMBERS, type PageProjection, type RoomsServerView, type State } from "./store.ts";
import { serverAskFor } from "../../lib/text/session.ts";
import type { RoomsPermission } from "../../lib/session_content_data.ts";
import type { Conv, DmConv, RoomConv, Standing } from "./conversation.ts";
import { archiveShareBearer, botBearer, roomBearer, type RoomBearerKind } from "./session/bearer.ts";
import { directRoute } from "./session/direct_route.ts";
import { useManagedSession } from "./session/managed/context.tsx";
import { conversationById } from "./session/managed/conversation_lookup.ts";
import { noteTrouble, serverOrAsk } from "./store.ts";
import { type Followed, keyOf, type ManagedFollowing, type Wanted } from "./session/managed/following.ts";
import { refusalText } from "../../lib/text/failure.ts";

const RoomsProjectionContext = createContext<PageProjection | null>(null);

/** The page's presentation, for as long as the page. Every tree the page
 * renders stands in it, including the screen that runs before any session
 * exists, because a refusal met there opens the same error card the
 * established page opens. `PageSurface` in main.tsx is where it goes on. */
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

/** The bearer string behind a room's authority token, read from the session
 * snapshot as the control draws. The token on the conversation is what moves
 * when the string does, so a control drawing from `conv` reads the current
 * string every time it draws. `undefined` while the read is on its way or
 * after it failed, and `null` once it answered that there is no string: the
 * session holds a live reference somebody handed it, or this view may not
 * share links (a control that says which asks `permits("shareCustody")`). */
export function useRoomBearer(conv: RoomConv | null, kind: RoomBearerKind): string | null | undefined {
	const session = useManagedSession();
	const load = useCallback(() => conv == null ? Promise.resolve(null) : roomBearer(session, conv, kind), [
		session,
		conv?.persistId,
		kind,
	]);
	const select = () => {
		const row = conversationById(session.current, conv?.persistId);
		return row?.kind === "room"
			? kind === "link" ? row.access : kind === "manager" ? row.control : row.moderator
			: null;
	};
	return useCustodyFact(load, select, managedText.capabilityExport);
}

/** The link behind a lasting archive share, read the same way. */
export function useArchiveShareBearer(id: string): string | null | undefined {
	const session = useManagedSession();
	const load = useCallback(() => archiveShareBearer(session, id), [session, id]);
	return useCustodyFact(
		load,
		() => session.current?.intent.archiveShares?.find((row) => row.id === id)?.access,
		managedText.capabilityExport,
	);
}

/** The operator link a saved bot row holds, read the same way. */
export function useBotBearer(id: string): string | null | undefined {
	const session = useManagedSession();
	const load = useCallback(() => botBearer(session, id), [session, id]);
	return useCustodyFact(
		load,
		() => session.current?.intent.bots?.find((row) => row.id === id)?.link,
		managedText.capabilityExport,
	);
}

/** The transport an open direct line runs over, read from the session its
 * installed route is exported on: null while no session carries the line, and
 * undefined while the read is in flight or failed. */
export function useDirectRoute(conv: DmConv | null): string | null | undefined {
	const session = useManagedSession();
	const load = useCallback(() => conv == null ? Promise.resolve(null) : directRoute(session, conv), [
		session,
		conv?.persistId,
	]);
	const select = () => {
		const row = conversationById(session.current, conv?.persistId);
		return row?.kind === "direct" ? row.access : null;
	};
	return useCustodyFact(load, select, managedText.directRoute);
}

/** One fact behind a custody key, read when the key or the view's access
 * changes and reported as trouble under `title` when the read fails. */
function useCustodyFact(
	load: () => Promise<string | null>,
	select: () => string | null | undefined,
	title: string,
): string | null | undefined {
	const session = useManagedSession();
	const projection = useRoomsProjection();
	// A custody generation identifies an immutable occurrence. Unrelated workspace
	// edits neither replace it nor invalidate its recipe. Admission changes still
	// clear the view immediately and require a fresh authorized read.
	const revision = useSyncExternalStore(
		session.subscribe,
		() => JSON.stringify([select(), session.access]),
		() => "",
	);
	// A failed read stays unknown: `null` is the session's answer that no text
	// exists, and a failure is no answer.
	const [result, setResult] = useState<
		{ load: typeof load; revision: string; value: string | null | undefined } | null
	>(null);
	useEffect(() => {
		let current = true;
		void load().then((value) => {
			if (current) setResult({ load, revision, value });
		}, (error) => {
			if (current) {
				setResult({ load, revision, value: undefined });
				noteTrouble(projection, title, refusalText(error));
			}
		});
		return () => {
			current = false;
		};
	}, [load, revision, projection, title]);
	return result?.load === load && result.revision === revision ? result.value : undefined;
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
 *
 * Which access applies is `effectiveRoomsSessionAccess`'s answer and not this
 * one's: a browser holding its own session is not under a link's access at all
 * and can never be paused, and an attached one that has not been answered yet
 * is not paused either. Deciding that here a second time is how the two drift
 * into disagreeing about the same browser. */
export function useSessionPaused(): boolean {
	return useRoomsState((state) => state.managedAccess.status !== "active");
}
export function useSessionPermission(permission: RoomsPermission): boolean {
	return useRoomsState((state) =>
		state.managedAccess.status === "active" &&
		state.managedAccess.effective?.permissions.includes(permission) === true
	);
}

function noWorkspaceSubscription(): () => void {
	return () => {};
}

/** Whether this workspace can post a line into the named conversation. */
export function useConversationPosting(key: string | undefined): boolean {
	const page = useContext(RoomsProjectionContext);
	const read = () => {
		if (page == null || key == null) return false;
		const { convs, managedAccess } = page.get();
		if (
			managedAccess.status !== "active" ||
			managedAccess.effective?.permissions.includes("interactWorkspace") !== true
		) {
			return false;
		}
		const conv = convs.get(key);
		return conv?.type === "room"
			? conv.membership === "joined" && conv.membershipKind === "participant"
			: conv?.type === "dm" && conv.line === "live";
	};
	return useSyncExternalStore(page?.api.subscribe ?? noWorkspaceSubscription, read, read);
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

/** The live object `wanted` names, followed for as long as the caller is
 * mounted with it. Null is the absence of a wish, and answers null. */
export function useFollowed(wanted: Wanted | null): Followed | null {
	return useFollowedBy(useManagedSession().following, wanted);
}

/** The live object `wanted` names, followed through `following`, which a page
 * outside the managed workspace lacks: it follows nothing and answers null. */
export function useFollowedBy(following: ManagedFollowing | null, wanted: Wanted | null): Followed | null {
	// One wish holds still while its key does, whichever object carries it.
	const key = wanted == null ? null : keyOf(wanted);
	// eslint-disable-next-line react-hooks/exhaustive-deps -- keyed on what the wish names, not the object
	const stable = useMemo(() => wanted, [key]);
	const read = () => stable == null || following == null ? null : following.read(stable);
	return useSyncExternalStore(
		useCallback((changed: () => void) => {
			if (stable == null || following == null) return () => {};
			const give = following.want(stable);
			const unsubscribe = following.subscribe(stable, changed);
			return () => {
				unsubscribe();
				give();
			};
		}, [following, stable]),
		read,
		read,
	);
}
