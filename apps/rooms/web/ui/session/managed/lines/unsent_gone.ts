// Says when words this page alone held went with their conversation or with
// access to the session. The page cannot give them back, so silence would hide
// the loss.
import { unsentGone, unsentGoneInPause, unsentGoneWithAccess } from "../../../../../lib/text/conversation.ts";
import { type Conv, isSessionConv, type SessionConv } from "../../../rooms/conversation.ts";
import type { PageProjection } from "../../../store/projection.ts";
import * as store from "../../../store.ts";
import { convCalled } from "../../../content/text.ts";
import type { WorkspaceSnapshot } from "../model.ts";
import type { ManagedRoomsSession } from "../session.ts";

type Holder = Pick<ManagedRoomsSession, "access" | "drafts" | "freshness" | "withdrawn">;

/** A draft waits out a pause, so a paused session has not lost one. */
function holdsAlone(projection: PageProjection, session: Holder, row: Conv): boolean {
	return store.holdsUnsentIn(projection.get(), row.key) ||
		(isSessionConv(row) && session.access.status !== "paused" && session.drafts.holdsAlone(row.persistId));
}

/** `row` is going from the page. */
export function sayUnsentGone(projection: PageProjection, session: Holder, row: SessionConv): void {
	if (holdsAlone(projection, session, row)) store.toast(projection, "failure", unsentGone(convCalled(row)));
}

/** Access was paused or withdrawn. A withdrawal also ends the drafts an
 * earlier pause kept, whose conversations are no longer `shown`. A session this
 * page closes says nothing. */
export function sayUnsentGoneWithAccess(projection: PageProjection, session: Holder, shown: readonly Conv[]): void {
	if (session.freshness === "closed") return;
	const held = shown.some((row) => holdsAlone(projection, session, row));
	const kept = session.withdrawn && session.drafts.retireAbsent([]);
	if (held || kept) store.toast(projection, "failure", unsentGoneWithAccess);
}

/** Let go of the drafts a pause kept for conversations that ended during it. */
export function sayUnsentGoneInPause(
	projection: PageProjection,
	session: Holder,
	{ conversations }: WorkspaceSnapshot["intent"],
): void {
	if (session.drafts.retireAbsent(conversations)) store.toast(projection, "failure", unsentGoneInPause);
}
