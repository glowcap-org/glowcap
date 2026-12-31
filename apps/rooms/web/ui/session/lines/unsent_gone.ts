// Says when words this page alone held went with their conversation or with
// access to the session. The page cannot give them back, so silence would hide
// the loss.
import { unsentGone, unsentGoneInPause, unsentGoneWithAccess } from "../../../../lib/text/conversation.ts";
import { type Conv, isSessionConv, type SessionConv } from "../../state/chat/conversation.ts";
import type { RoomsStore } from "../../state/store.ts";
import * as state from "../../state/all.ts";
import { convCalled } from "../../content/text.ts";
import type { WorkspaceSnapshot } from "../model.ts";
import type { RoomsSession } from "../session.ts";

type Holder = Pick<RoomsSession, "access" | "drafts" | "freshness" | "withdrawn">;

/** A draft waits out a pause, so a paused session has not lost one. */
function holdsAlone(store: RoomsStore, session: Holder, row: Conv): boolean {
	return state.holdsUnsentIn(store.get(), row.key) ||
		(isSessionConv(row) && session.access.status !== "paused" && session.drafts.holdsAlone(row.persistId));
}

/** `row` is going from the page. */
export function sayUnsentGone(store: RoomsStore, session: Holder, row: SessionConv): void {
	if (holdsAlone(store, session, row)) state.toast(store, "failure", unsentGone(convCalled(row)));
}

/** Access was paused or withdrawn. A withdrawal also ends the drafts an
 * earlier pause kept, whose conversations are no longer `shown`. A session this
 * page closes says nothing. */
export function sayUnsentGoneWithAccess(store: RoomsStore, session: Holder, shown: readonly Conv[]): void {
	if (session.freshness === "closed") return;
	const held = shown.some((row) => holdsAlone(store, session, row));
	const kept = session.withdrawn && session.drafts.retireAbsent([]);
	if (held || kept) state.toast(store, "failure", unsentGoneWithAccess);
}

/** Let go of the drafts a pause kept for conversations that ended during it. */
export function sayUnsentGoneInPause(
	store: RoomsStore,
	session: Holder,
	{ conversations }: WorkspaceSnapshot["intent"],
): void {
	if (session.drafts.retireAbsent(conversations)) state.toast(store, "failure", unsentGoneInPause);
}
