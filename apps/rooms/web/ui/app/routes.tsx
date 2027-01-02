// The page's address, and what standing at one means.
//
// The store stays the one authority for what the page shows; the address is
// how it is reached, so a conversation can be shared as a link, a
// reload lands where it says, and the browser's back and forward walk the
// same history every other site's do. Two one-way flows keep that from
// becoming two authorities: a route element translates the address into the
// store's own idempotent intents (`showRoom`, `selectDirectory`, `startDm`,
// `showConv`, each already "show it, getting there if needed"), and one
// store subscription writes the active conversation back onto the address when
// they disagree.
// Each flow stops where the other one starts, so a change converges in one
// hop.
//
// Every route here files what it names as an act, with `link` for its source,
// so a surface that ends up standing in for the conversation (the join card,
// when the reader has no name on the directory yet) answers the link rather
// than whatever somebody typed last. The two routes that file nothing are the
// front page and the address nothing answers, and that is the same rule from
// the other side: landing there is where the application puts a reader when
// something closes, so treating it as a fresh act would let the card's own
// arrival wipe the act that raised it. See `intent.ts`.
//
// An address decides which conversation is open and nothing else. Whether
// the rail is open, whether the phone is on its list screen, whether the
// roster sheet is up. Those are the reader's, not the link's, so every verb
// used here is the selection-only half of its pair (`showRoom` beside
// `pickRoom`, `showConv` beside `switchTo`, `clearConv` beside
// `showJoinCard`). Following a link never rearranges the furniture.
//
// What an address says is only ever a place to stand, never authority: a
// room link names a room the way typing its name into the join card would,
// and a private room's unguessable key stays out of the address entirely.
// Its path carries the label under `#private=1`, which reopens the held
// conversation in this tab and degrades to the plain join card anywhere
// else. The `dm` page-configuration parameter rides along on every
// address the mirror writes, keeping `dm_transport.ts`'s bookmark contract.

import { invariant } from "../../../lib/invariant.ts";
import { errorMessage } from "../../../lib/error_message.ts";
import * as state from "../state/all.ts";
import { useEffect, useLayoutEffect, useMemo, useRef } from "react";
import { createBrowserRouter, Outlet, RouterProvider, useLocation, useParams, useRouteError } from "react-router";
import { Layout } from "./Layout.tsx";
import { OpsRoute } from "../operations/OpsRoute.tsx";
import { useCommitments } from "../behavior/commitment.tsx";
import { coveringReload, handOffNow, reloadNow } from "../browser/opening_screen.ts";
import { installRouting } from "./navigate.ts";
import { Button } from "../controls/Button.tsx";
import { Said } from "../controls/Said.tsx";
import * as places from "./places.ts";
import { dirAddress } from "../state/rooms/directory_address.ts";
import { directoryId } from "../rust/application.ts";
import { useSessionActs } from "../session/acts.ts";
import { implied, named } from "../state/joining/intent.ts";
import { holdHistory } from "./history_hold.ts";
import { useRoomsState } from "../state/use_state.ts";
import type { DmConv } from "../state/chat/conversation.ts";
import {
	addressAt,
	addressFields,
	directoryAddress,
	dmAddress,
	joinAddress,
	joinAddressOf,
	pageSearch,
	roomAddress,
	withPageSearch,
} from "../state/route_address.ts";
import type { RoomsTab } from "../session/tab.ts";
import { pagePath, routerBasename } from "../browser/base_path.ts";
import { onOperations } from "../state/operations/address.ts";
import { crashReload, crashSessionKept, crashTitle } from "../../../lib/text/page.ts";
import { sameName } from "../../../lib/limits.ts";
import { serverAskFor, serverNeedHome } from "../../../lib/text/session.ts";

let routingPage: RoomsTab | null = null;
let mirrored: string | null = null;
let mirroredHeld: boolean | null = null;
let stopAddressMirror: (() => void) | null = null;

function routing(): RoomsTab {
	invariant(routingPage != null, "rooms: routing started before the page existed");
	return routingPage;
}

/** The address the page stands at, below its base, as every address here is
 * written. The router keeps the browser's own path, base and all. */
function standing(): string {
	const { pathname, search, hash } = router.state.location;
	return addressAt({ pathname: pagePath(pathname), search, hash });
}

/** Bind the one page this tab's address mirror and route elements act on.
 * Called once the session UI loads, before anything navigates.
 *
 * The write-back half: when the active conversation *changes*, the address
 * follows. Only a transition writes: a deep link is an address standing
 * ahead of the conversation it names (the join it starts takes time), and a
 * mirror that wrote on every store tick would fold it back to the front
 * before the arrival could act. Opening somewhere new is a step the back
 * button can retrace, so it pushes. Standing back at the front is where
 * closures land, so it replaces rather than minting an entry that would only
 * lead forward to a conversation that just closed.
 *
 * A room's privacy is what its policy says, and a new room's policy arrives
 * after the room opens. When it settles the open room's address is replaced in
 * place, so a private room never keeps the address of a listed one. */
export function bindRoomsRouting(tab: RoomsTab): void {
	routingPage = tab;
	installRouting({ navigateTo, addressOfActive, standOnActive });
	const heldOf = (active: string | null): boolean | null => {
		const conv = active === null ? null : tab.store.get().convs.get(active) ?? null;
		return conv?.type === "room" ? conv.held : null;
	};
	mirrored = tab.store.get().activeKey;
	mirroredHeld = heldOf(mirrored);
	stopAddressMirror?.();
	stopAddressMirror = tab.store.subscribe(() => {
		// Closing clears the store. The outgoing page must leave the
		// destination chosen by the reload intact.
		if (coveringReload()) return;
		const active = tab.store.get().activeKey;
		const held = heldOf(active);
		if (active === mirrored && held === mirroredHeld) return;
		const settled = active === mirrored;
		mirrored = active;
		mirroredHeld = held;
		// Standing on /ops is an explicit route, independent of whichever
		// conversation remains active behind the Operations surface. Background
		// restoration may select or retire a conversation; neither may overwrite a
		// deep link. Explicit room and join acts leave through the app's
		// acts, which navigate after changing the active conversation.
		if (onOperations(router.state.location.pathname)) return;
		const want = addressOfActive();
		// The front already stands for the card, whatever filled its fields.
		if (want === standing() || (active === null && pagePath(router.state.location.pathname) === "/")) return;
		void router.navigate(want, { replace: active === null || settled });
	});
}

/** The address the active conversation should stand at. */
function addressOfActive(): string {
	const s = routing().store.get();
	const search = pageSearch();
	const conv = s.activeKey === null ? null : s.convs.get(s.activeKey) ?? null;
	// Nothing open, and a link put the card up: the card is what is showing,
	// and its address is the act's. Without this the mirror, which runs when the
	// selection clears, would fold a `/join#room=…` a route had just landed on
	// back to `/`, and the address would be wrong twice in one arrival. A card
	// nobody linked to, reached by a press or by the page opening, is the front.
	if (conv === null) {
		return s.reaching.source === "link" ? joinAddressOf(s.reaching) : withPageSearch("/", search);
	}
	if (conv.type === "directory") {
		return directoryAddress(conv.dir === s.homeDirectory ? {} : { directory: dirAddress(s.dirs, conv.dir) });
	}
	if (conv.type === "dm") return dmAddress(conv.id);
	if (conv.held) {
		// The label is on screen already; the key is the reference and stays
		// out of the address.
		return roomAddress(conv.id, { private: true });
	}
	return roomAddress(conv.id, conv.dir === s.homeDirectory ? {} : { directory: dirAddress(s.dirs, conv.dir) });
}

/** Say where the reader ended up, when it is not where they asked to go.
 *
 * Replacing rather than pushing, because this is the same arrival corrected
 * and not a second one: a Back that returned them to the address that could
 * not be honored would send them straight here again, which is a loop instead
 * of a way out. Silent when the address is already right, so a route that did
 * what it said costs nothing.
 *
 * `router` is declared below and read only when this runs, which is after the
 * module has finished loading. */
function replaceWith(path: string): void {
	if (path === standing()) return;
	void router.navigate(path, { replace: true });
}

/** The page kept the conversation it shows, so an address that moved ahead to
 * another one comes back to it. Operations keeps its own. */
function standOnActive(): void {
	if (!onOperations(router.state.location.pathname)) replaceWith(addressOfActive());
}

/** One dispatch per arrival at an address. A route's intent may have to wait
 * (the directory is still connecting), so "fired" is recorded only when an
 * actionable branch ran, and the effect retries as the store changes until
 * one does. React's strict double-mount reuses the same record, so a waiting
 * intent never dispatches twice. */
function useArrival(location: { key: string; pathname: string; search: string; hash: string }): {
	done(): boolean;
	mark(): void;
} {
	const address = addressAt(location);
	const key = location.key;
	const fired = useRef<{ key: string; address: string } | null>(null);
	// Only the committed route's effect can consume an arrival. Strict Mode
	// may replay that effect without rendering another copy of the route.
	return useMemo(() => ({
		done() {
			const last = fired.current;
			if (last?.key === key && last.address === address) return true;
			fired.current = null;
			return false;
		},
		mark() {
			fired.current = { key, address };
		},
	}), [key, address]);
}

function RoomRoute() {
	const acts = useSessionActs();
	const { name = "" } = useParams();
	const routed = useLocation();
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dirs = useRoomsState((state) => state.dirs);
	const arrival = useArrival(routed);
	const fields = addressFields(routed);
	const dirParam = fields.get("dir") ?? "";
	const isPrivate = fields.get("private") === "1";
	// Only a private link can be waiting on the held rooms. Look through
	// them on arrival, never in a selector run on every draft change.
	const conversations = useRoomsState((now) => isPrivate ? now.convs : null);
	useEffect(() => {
		if (arrival.done() || name === "") return;
		// The store-to-address mirror may have brought us here because a rail
		// press already selected this conversation. In that direction the address
		// is an acknowledgement, not a second lookup. Looking the name up again
		// can select a different key once rich directory discovery learns an exact
		// publication id (especially for a bridge retained by an older shared
		// session), and the shared session then projects its real selection back.
		// Comparing the complete canonical address preserves the one-way flow
		// without pretending the human-readable path is publication identity.
		if (addressOfActive() === addressAt(routed)) {
			arrival.mark();
			return;
		}
		if (conversations != null) {
			// Only a conversation this tab already holds: a private room cannot
			// be reached by name, and prefixing the join card with its label
			// would create a public room wearing it. So the card that stands in
			// names no room, and says only the one thing this link does imply,
			// which is that it was about somewhere on this page's directory.
			const held = [...conversations.values()].find((conv) =>
				conv.type === "room" && conv.held && conv.id === name
			);
			if (held !== undefined) {
				state.showConv(routing().store, held.key);
				arrival.mark();
				return;
			}
			if (routing().store.get().homeDirectory === null) return; // the effect refires when the directory lands
			if (state.roomPolicyPending({ convs: conversations }, name)) return; // the effect refires when its policy lands
			// The card names no room, so neither does its address; what it keeps
			// is that this was about somewhere on this page's directory, which
			// an empty `dir=` says. `/join` files the act.
			replaceWith(joinAddress({ directory: "" }));
			arrival.mark();
			return;
		}
		if (dirParam !== "") {
			const known = directoryId(dirParam);
			if (known !== null && routing().store.get().dirs.has(known)) {
				if (!places.showRoom(routing(), acts, known, name)) {
					replaceWith(
						joinAddress({ room: name, directory: dirAddress(routing().store.get().dirs, known) }),
					);
				}
			} else {
				replaceWith(joinAddress({ room: name, address: dirParam }));
			}
			arrival.mark();
			return;
		}
		const home = routing().store.get().homeDirectory;
		if (home === null) return; // the effect refires when the directory lands
		// A room the page's own directory does not hold yet, with no name to
		// enter it under, is the card asking for one: the room named, the
		// directory implied.
		if (!places.showRoom(routing(), acts, home, name)) replaceWith(joinAddress({ room: name, directory: "" }));
		arrival.mark();
	}, [arrival, acts, routed, name, dirParam, homeDirectory, dirs, conversations]);
	return null;
}

function DmRoute() {
	const acts = useSessionActs();
	const { nick = "" } = useParams();
	const routed = useLocation();
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dirs = useRoomsState((state) => state.dirs);
	const conversations = useRoomsState((state) => state.convs);
	const arrival = useArrival(routed);
	useEffect(() => {
		if (arrival.done() || nick === "") return;
		const now = routing().store.get();
		// A line with that person, already open here, is what this address asks
		// for. Two introductions to one nick are two conversations and the
		// address can name only the person, so the newest is the best it can do
		// for a reader arriving cold, but it is the wrong answer for a reader
		// who just chose the older one. Standing on it and reading the newest
		// back off the address would take them off the conversation they opened,
		// and the mirror writes this address whenever a line with them is shown.
		const standing = now.activeKey === null ? null : now.convs.get(now.activeKey) ?? null;
		if (standing?.type === "dm" && sameName(standing.id, nick)) {
			arrival.mark();
			return;
		}
		// The newest open line to that nick, because a nick is a directory's
		// grant rather than an identity: two introductions are two
		// conversations, and the address can only name the person as granted
		// now.
		let open: DmConv | undefined;
		for (const conv of now.convs.values()) {
			if (conv.type === "dm" && sameName(conv.id, nick)) open = conv;
		}
		if (open !== undefined) {
			state.showConv(routing().store, open.key);
			arrival.mark();
			return;
		}
		if (state.actingDir(now) === null) {
			// A page with no directory has none to find the person in: it asks
			// for a Rooms server and picks this address up after the reload.
			if (state.serverOrAsk(routing().store, serverAskFor(serverNeedHome), () => dmAddress(nick)) == null) {
				arrival.mark();
			}
			return;
		}
		acts.startDm(nick);
		arrival.mark();
	}, [arrival, acts, nick, homeDirectory, dirs, conversations]);
	return null;
}

function JoinRoute() {
	const routed = useLocation();
	const arrival = useArrival(routed);
	useEffect(() => {
		if (arrival.done()) return;
		const fields = addressFields(routed);
		const room = fields.get("room");
		const address = fields.get("address");
		// `dir=` is the directory the address stands on rather than one the link
		// named: a room route that could not open its room lands here with that
		// much still true. Named outranks implied when an address carries both.
		const directory = fields.get("dir");
		const nick = fields.get("nick");
		// A bare /join is a reader asking for the card and naming nothing, so
		// every field falls through to what this browser last used. Naming a
		// room or an address is a deep link, and each part it names is named
		// outright: a link that says where is answered there whatever was used
		// last, and one that says only which room leaves the where alone.
		places.reachFor(routing(), {
			source: "link",
			room: room === null ? undefined : named(room),
			address: address !== null ? named(address) : directory !== null ? implied(directory) : undefined,
			nick: nick === null ? undefined : named(nick),
			roomPreset: fields.get("private") === "1" ? named("private") : undefined,
		});
		arrival.mark();
	}, [arrival, routed]);
	return null;
}

/** A directory conversation's address: `/directory` for this page's directory,
 * `/directory#dir=` for any other, the same field a room on another
 * directory uses. The view is not a workspace row; the address names which
 * one to recreate. */
function DirectoryRoute() {
	const routed = useLocation();
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dirs = useRoomsState((state) => state.dirs);
	const arrival = useArrival(routed);
	const dirParam = addressFields(routed).get("dir") ?? "";
	useEffect(() => {
		if (arrival.done()) return;
		if (addressOfActive() === addressAt(routed)) {
			arrival.mark();
			return;
		}
		if (dirParam !== "") {
			const known = directoryId(dirParam);
			if (known !== null && routing().store.get().dirs.has(known)) {
				places.selectDirectory(routing(), known);
			} else replaceWith(joinAddress({ address: dirParam }));
			arrival.mark();
			return;
		}
		const home = routing().store.get().homeDirectory;
		if (home === null) {
			// A page with no Rooms server has no home directory to wait for.
			if (
				state.serverOrAsk(routing().store, serverAskFor(serverNeedHome), () => directoryAddress()) == null
			) {
				arrival.mark();
			}
			return;
		}
		places.selectDirectory(routing(), home);
		arrival.mark();
	}, [arrival, routed, dirParam, homeDirectory, dirs]);
	return null;
}

/** Whether the page has moved since it loaded. */
let moved = false;

/** The front page, which a reader reaches two ways that mean opposite things.
 *
 * Going there closes what was open, and that is the act this clears. Loading
 * there is not an act at all: it is the address every tab starts at before
 * anything has said what is open, and what says so arrives after. A workspace
 * restores the conversation it was left on, and an attached session states the
 * one it is on for every tab sharing it. So clearing on the first arrival
 * closes the conversation the page was in the middle of opening.
 *
 * A conversation already open when the page loads takes the entry's address, so
 * Back returns to it. Coming back to the entry the tab loaded on is going there,
 * and gives it a key of its own, which every front the reader went to has. A
 * reload keeps the key, so it stays at the front. */
function IndexRoute() {
	const routed = useLocation();
	const arrival = useArrival(routed);
	useEffect(() => {
		if (arrival.done()) return;
		arrival.mark();
		if (routed.key === "default") {
			if (moved) void router.navigate(standing(), { replace: true });
			else if (routing().store.get().activeKey !== null) standOnActive();
			return;
		}
		routing().session?.openings.dismiss();
		if (routing().store.get().activeKey !== null) state.clearConv(routing().store);
	}, [arrival, routed.key]);
	return null;
}

/** An address nothing answers folds back to the front, replacing itself so
 * the dead entry does not linger in history. */
function ElsewhereRoute() {
	useEffect(() => {
		void router.navigate(withPageSearch("/", pageSearch()), { replace: true });
	}, []);
	return null;
}

/** The page's forms, once the shell stands. */
let asks: ReturnType<typeof useCommitments> | null = null;

/** The one screen, mounted once for every address. The matched child is
 * navigation logic with nothing to draw. */
function Shell() {
	const commitments = useCommitments();
	useLayoutEffect(() => {
		asks = commitments;
	});
	return (
		<>
			<Layout />
			<Outlet />
		</>
	);
}

/** What a reader sees when a route element throws: the crash card in the
 * page's own voice, in place of react-router's developer screen. The opening
 * screen comes down first, because a card explaining a crash to a reader who
 * cannot see it is not an explanation. */
function RouteCrash() {
	const failed = useRouteError();
	const leaving = coveringReload();
	useEffect(() => {
		if (!leaving) handOffNow();
	}, [leaving]);
	if (leaving) return null;
	const message = errorMessage(failed);
	return (
		<div className="crash" role="alert">
			<h2>{crashTitle}</h2>
			<Said kind="failure">{message}</Said>
			<p>{crashSessionKept}</p>
			<Button variant="quiet" onClick={() => reloadNow()}>{crashReload}</Button>
		</div>
	);
}

/** Asks before the browser's Back or Forward leaves the page over a form that
 * goes with it. The address comes back until the reader answers, or until a
 * save in flight lands. Every other way out is a control that asks for itself
 * (`useLeavePage`). */
const arrived = holdHistory({
	holds: () => {
		const to = addressAt({ pathname: pagePath(), search: location.search, hash: location.hash });
		if (to === standing() || asks?.holds({ leaving: "page" }) !== true) return false;
		// Another way of writing the address of what is open moves nothing.
		return onOperations(router.state.location.pathname) || to !== addressOfActive();
	},
	ask: (step) => asks?.request(step, { leaving: "page" }),
	recall: (step) => asks?.recall(step),
});

const router = createBrowserRouter([
	{
		errorElement: <RouteCrash />,
		children: [
			{
				element: <Shell />,
				children: [
					{ index: true, element: <IndexRoute /> },
					{ path: "join", element: <JoinRoute /> },
					{ path: "directory", element: <DirectoryRoute /> },
					{ path: "room/:name", element: <RoomRoute /> },
					{ path: "dm/:nick", element: <DmRoute /> },
					// The operations namespace: /ops lands on the held panes,
					// /ops/<pane> stands on one, /ops/<pane>/<page> on a page
					// under it, and a pane this tab does not hold is a gate
					// asking for its capability. The sidebar and top bar stay up
					// and Layout swaps the content cell, so these too are
					// navigation logic with nothing to draw.
					{ path: "ops", element: <OpsRoute /> },
					{ path: "ops/:pane", element: <OpsRoute /> },
					{ path: "ops/:pane/:page", element: <OpsRoute /> },
					{ path: "*", element: <ElsewhereRoute /> },
				],
			},
		],
	},
], { basename: routerBasename() });
arrived();
let stood = router.state.location;
router.subscribe(({ location: now }) => {
	if (now === stood) return;
	stood = now;
	moved = true;
	arrived();
});

/** Navigate imperatively from outside the tree: the peer table's verbs run
 * in module scope, where no hook is available. */
function navigateTo(path: string): void {
	void router.navigate(path);
}

export function RoomsRouter() {
	// Browser history is synchronous and observable before a transition commits.
	// Keep its matched route in the same update so an immediate Back cannot arrive
	// while the router still believes it is standing on the previous entry.
	return <RouterProvider router={router} useTransitions={false} />;
}
