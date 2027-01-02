// The links and routes a session keeps, read as the control that shows one is
// drawn. Only cards and Settings show them, so the page opens without this.

import { useCallback, useSyncExternalStore } from "react";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { type Answer, useAnswer } from "../behavior/answer.ts";
import type { DmConv, RoomConv } from "../state/chat/conversation.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { archiveShareBearer, directRoute, roomBearer, type RoomBearerKind } from "../session/custody_reads.ts";
import { useSession } from "../session/context.tsx";
import { conversationById } from "../session/conversation_lookup.ts";
import { noteTrouble } from "../state/all.ts";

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
	const session = useSession();
	const id = conv?.persistId;
	const load = useCallback(() => roomBearer(session, id, kind), [session, id, kind]);
	const select = () => {
		const row = conversationById(session.current, id);
		return row?.kind === "room"
			? kind === "link" ? row.access : kind === "manager" ? row.control : row.moderator
			: null;
	};
	return useSessionFact(load, select, sessionNotices.capabilityExport);
}

/** The link behind a lasting archive share, read the same way. */
export function useArchiveShareBearer(id: string): SessionFact {
	const session = useSession();
	const load = useCallback(() => archiveShareBearer(session, id), [session, id]);
	return useSessionFact(
		load,
		() => session.current?.intent.archiveShares?.find((row) => row.id === id)?.access,
		sessionNotices.capabilityExport,
	);
}

/** The transport an open direct line runs over, read from the session its
 * installed route is exported on: null while no session carries the line. */
export function useDirectRoute(conv: DmConv | null): SessionFact {
	const session = useSession();
	const id = conv?.persistId;
	const load = useCallback(() => directRoute(session, id), [session, id]);
	const select = () => {
		const row = conversationById(session.current, id);
		return row?.kind === "direct" && !row.closed ? row.access : null;
	};
	return useSessionFact(load, select, sessionNotices.directRoute, "observeWorkspace");
}

/** One fact behind a custody key, read when the key or the view's access
 * changes and again when a reader asks. A failed read is also filed as
 * trouble under `title`. */
export function useSessionFact(
	load: () => Promise<string | null>,
	select: () => string | null | undefined,
	title: string,
	permission: "shareCustody" | "observeWorkspace" = "shareCustody",
): SessionFact {
	const session = useSession();
	const store = useRoomsStore();
	// A custody generation identifies an immutable occurrence. Unrelated workspace
	// edits neither replace it nor invalidate its recipe. Admission changes still
	// clear the view immediately and require a fresh authorized read.
	const revision = useSyncExternalStore(
		session.subscribe,
		() => {
			if (!session.permits(permission)) return null;
			const key = select();
			return key == null ? null : JSON.stringify([key, session.access]);
		},
		// Before the session is observed, the field is still waiting.
		() => "",
	);
	// oxlint-disable-next-line react/exhaustive-deps -- `revision` makes another question of the same read
	const ask = useCallback(() => load(), [load, revision]);
	const { value, ...answer } = useAnswer(revision == null ? null : ask, "", (why) => noteTrouble(store, title, why));
	return { ...answer, value: value ?? null, none: revision == null || value === null };
}
