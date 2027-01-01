// The application owns session-opening advice. Preserve unknown thrown text.
// A break in the transport on the way names the server the dial went
// through, because that is the address a person can check: the Rooms server
// when this browser has one, since every dial passes it, and otherwise the
// relay door of the link being attached, which this browser opened by itself.
// `server` is the one in use, or null on a static page that chose none, and
// `link` is the capability being attached, when the act has one.
import { roomsErrorIn, SESSION_STATE_UNREADABLE } from "../../../../lib/error_codes.ts";
import type { RoomsStore } from "../../state/store.ts";
import { capabilityDoors } from "../../rust/application.ts";
import {
	doorUnreachable,
	type FailureRewording,
	failureView,
	renderFailure,
	reworded,
	transportBreak,
} from "../../../../lib/text/failure.ts";

/** An attach reaches for a session. */
const ATTACHING: FailureRewording = new Map([
	["peer-unreachable", "session-unreachable"],
	["member-unreachable", "session-unreachable"],
]);

export function attachedSessionFailureText(
	error: unknown,
	server: { readonly base: string } | null,
	link: string | null = null,
): string {
	const broke = transportBreak(error);
	if (broke !== null) {
		const through = server != null
			? new URL(server.base).host
			: link == null
			? null
			: capabilityDoors(link)?.relay?.host ?? null;
		if (through != null) return doorUnreachable("session", through, broke);
	}
	return renderFailure(reworded(failureView(error), ATTACHING));
}

/** What setup says when an act that opens a session fails with `error`, on
 * the way to `link` when the act has one. Saved data this version can't read
 * is said once, by setup's own notice beside the way out, so a failure the
 * page holds as that fact says nothing here. */
export function setupRefusal(store: RoomsStore, error: unknown, link: string | null = null): string {
	if (store.get().savedSessionUnreadable && roomsErrorIn(error)?.code === SESSION_STATE_UNREADABLE) return "";
	return attachedSessionFailureText(error, store.get().server, link);
}
