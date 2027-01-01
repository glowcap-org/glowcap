// What the page does for the tab and the reader rather than what it draws: the
// window title, the palette the stylesheet reads, and what coming back to a
// conversation catches up. Each reads only what it acts on, so none of them
// draws the page again.
import { directoryName } from "../state/rooms/directory_name.ts";
import { useEffect } from "react";
import { brandRoomsTitle } from "../../../lib/text/page.ts";
import { operationsTitle } from "../../../lib/text/settings.ts";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import * as state from "../state/all.ts";
import type { State } from "../state/store.ts";
import { roomCalled } from "../content/text.ts";

/** How long the "New messages" rule stays up once you have arrived. Long enough
 * to see where you left off, short enough not to become furniture. */
const UNREAD_RULE_MS = 1500;

/** What the window title calls the conversation on screen. */
function placeCalled(now: State): string {
	const conv = state.activeConvOf(now);
	if (conv === null) return "";
	switch (conv.type) {
		case "dm":
			return "@" + conv.id;
		case "directory":
			return directoryName(conv.dir, now.homeDirectory);
		case "room":
			return roomCalled(conv.id, conv.held);
	}
}

/** The window title: unread lines, where the reader is, and whose page it is. */
export function DocumentTitle({ ops }: { ops: boolean }) {
	const unread = useRoomsState(state.unreadTotal);
	const place = useRoomsState(placeCalled);
	const where = ops ? operationsTitle : place;
	useEffect(() => {
		document.title = (unread > 0 ? "(" + unread + ") " : "") +
			(where ? where + " · " : "") + brandRoomsTitle;
	}, [unread, where]);
	return null;
}

/** The remembered theme, stamped where the stylesheet reads it. page.html
 * stamps the same value before the first paint, so a cold load does not flash
 * the other palette on its way here. */
export function DocumentTheme() {
	const theme = useRoomsState((state) => state.theme);
	useEffect(() => {
		document.documentElement.dataset.theme = theme;
		// The phone paints its own chrome around this page, and it takes the
		// colour from here. Read it back off the token the page paints with
		// rather than naming a colour twice: a palette that moves takes the
		// browser's bar with it, and the two cannot drift apart.
		const tint = document.querySelector('meta[name="theme-color"]');
		if (tint !== null) {
			const paper = getComputedStyle(document.documentElement).getPropertyValue("--paper").trim();
			if (paper !== "") tint.setAttribute("content", paper);
		}
	}, [theme]);
	return null;
}

/** What being on a conversation catches up. */
export function ReadOnArrival() {
	const store = useRoomsStore();
	const returns = useRoomsState((state) => state.returns);
	const activeKey = useRoomsState((state) => state.activeKey);
	// Coming back to the tab catches you up on the conversation you left open.
	useEffect(() => {
		if (returns === 0 || activeKey === null) return;
		state.markRead(store, activeKey);
	}, [store, returns, activeKey]);

	// The rule retires a moment after you arrive, however you arrived. This is its
	// own effect because arriving and coming back are different events: folding
	// the two together behind the return counter meant a tab that was never put
	// in the background never retired a rule at all, and it stayed up for the
	// life of the tab.
	useEffect(() => {
		if (activeKey === null) return;
		const done = setTimeout(() => state.clearUnreadRule(store, activeKey), UNREAD_RULE_MS);
		return () => clearTimeout(done);
	}, [store, returns, activeKey]);
	return null;
}
