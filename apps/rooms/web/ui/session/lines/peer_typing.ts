// Who is typing, and the rule that clears it.
//
// One answer for rooms and direct lines alike. A peer that goes quiet without
// sending the "off" is ordinary (a closed tab, a dropped connection), so every
// flag carries its own expiry.
import * as state from "../../state/all.ts";
import { silencedFrom } from "../../state/chat/conversation.ts";
import { TYPING_CLEAR_MS } from "../../../../lib/application_data.ts";
import type { RoomsTabParts } from "../tab.ts";

/** Auto-clear timers for peer typing flags, one per (conversation, peer). */
export class PageTyping {
	readonly timers = new Map<string, ReturnType<typeof setTimeout>>();
}

export function applyTyping(tab: RoomsTabParts, key: string, from: string, on: boolean): void {
	// The one indicator that was left outside the ignore authority: "bob is
	// typing…" over a log that will refuse bob's line promises a message that
	// never comes, again every time he types. A clear still applies, so a flag
	// set just before the ignore cannot linger.
	if (on && silencedFrom(from, false, tab.store.get().ignored)) return;
	const timerKey = `${key}\u0000${from}`;
	const running = tab.typing.timers.get(timerKey);
	if (running) clearTimeout(running);
	if (on) {
		tab.typing.timers.set(
			timerKey,
			setTimeout(() => {
				tab.typing.timers.delete(timerKey);
				state.setTyper(tab.store, key, from, false);
			}, TYPING_CLEAR_MS),
		);
	} else tab.typing.timers.delete(timerKey);
	state.setTyper(tab.store, key, from, on);
}
