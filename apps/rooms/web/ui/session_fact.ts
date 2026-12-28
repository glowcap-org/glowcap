// The links and routes a session keeps, read as the control that shows one is
// drawn. Only cards and Settings show them, so the page opens without this.

import { useCallback, useSyncExternalStore } from "react";
import { managedSessionText as managedText } from "../../lib/text/managed_session.ts";
import { type Answer, useAnswer } from "./answer.ts";
import type { DmConv, RoomConv } from "./conversation.ts";
import { useRoomsProjection } from "./hooks.ts";
import { archiveShareBearer, botBearer, roomBearer, type RoomBearerKind } from "./session/bearer.ts";
import { directRoute } from "./session/direct_route.ts";
import { useManagedSession } from "./session/managed/context.tsx";
import { conversationById } from "./session/managed/conversation_lookup.ts";
import { noteTrouble } from "./store.ts";

/** Something the session is asked for as a control draws it. */
export interface SessionFact extends Omit<Answer<string>, "value"> {
	/** The text, once the session has answered with some. */
	readonly value: string | null;
	/** Whether the session answered that it keeps none, which a view must not
	 * draw while it has yet to answer. */
	readonly none: boolean;
}

/** The bearer string behind a room's authority token, read from the session
 * snapshot as the control draws. The token on the conversation is what moves
 * when the string does, so a control drawing from `conv` reads the current
 * string every time it draws. `null` means there is no string: the session
 * holds a live reference somebody handed it, or this view may not share links
 * (a control that says which asks `permits("shareCustody")`). */
export function useRoomBearer(conv: RoomConv | null, kind: RoomBearerKind): SessionFact {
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
	return useSessionFact(load, select, managedText.capabilityExport);
}

/** The link behind a lasting archive share, read the same way. */
export function useArchiveShareBearer(id: string): SessionFact {
	const session = useManagedSession();
	const load = useCallback(() => archiveShareBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.archiveShares?.find((row) => row.id === id)?.access,
		managedText.capabilityExport,
	);
}

/** The operator link a saved bot row holds, read the same way. */
export function useBotBearer(id: string): SessionFact {
	const session = useManagedSession();
	const load = useCallback(() => botBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.bots?.find((row) => row.id === id)?.link,
		managedText.capabilityExport,
	);
}

/** The transport an open direct line runs over, read from the session its
 * installed route is exported on: null while no session carries the line. */
export function useDirectRoute(conv: DmConv | null): SessionFact {
	const session = useManagedSession();
	const load = useCallback(() => conv == null ? Promise.resolve(null) : directRoute(session, conv), [
		session,
		conv?.persistId,
	]);
	const select = () => {
		const row = conversationById(session.current, conv?.persistId);
		return row?.kind === "direct" ? row.access : null;
	};
	return useSessionFact(load, select, managedText.directRoute);
}

/** One fact behind a custody key, read when the key or the view's access
 * changes and again when a reader asks. A failed read is also filed as
 * trouble under `title`. */
function useSessionFact(
	load: () => Promise<string | null>,
	select: () => string | null | undefined,
	title: string,
): SessionFact {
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
	const ask = useCallback(() => load(), [load, revision]);
	const { value, ...answer } = useAnswer(ask, "", (why) => noteTrouble(projection, title, why));
	return { ...answer, value: value ?? null, none: value === null };
}
