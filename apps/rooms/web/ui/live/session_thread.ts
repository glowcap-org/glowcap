// How the page reaches the session a turn ran in: the turn's own whole copy
// names the session by the number its head links, and the session's copy is
// asked for through that turn. Chips and acts read the session's state here.
import { useMemo, useRef, useSyncExternalStore } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import { parseThread, type Thread } from "../../../lib/live/thread.ts";
import { parseTranscript, type Transcript } from "../../../lib/live/transcript.ts";
import { useFollowedBy } from "../hooks.ts";
import { copyOf, type DisplayStamp, type Followed, type Wanted } from "../session/managed/following.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { sameName } from "../../../lib/limits.ts";
import type { PageProjection } from "../store/projection.ts";

const noHistorySubscription = () => () => {};

/** The copy a follow holds, kept or live, or null before one arrives. */
export function stateOf(followed: Followed | null): string | null {
	return copyOf(followed)?.state ?? null;
}

/** `wanted`, followed through the managed workspace when the page has one. */
export function useFollowing(wanted: Wanted | null): Followed | null {
	const managed = useManagedSessionOrNull();
	return useFollowedBy(managed == null ? null : managed.following, wanted);
}

export function useCopy(wanted: Wanted | null): string | null {
	return stateOf(useFollowing(wanted));
}

/** A session as a turn names it: the turn's link and the number it links the session by. */
export interface NamedSession {
	readonly link: string;
	readonly reference: number;
	readonly parentDisplay?: DisplayStamp;
}

/** The session a chip reads once the copy of the turn at `link` says it ran
 * `within`. A newer turn's copy has not arrived, or not named its session, in
 * the moment after the turn's line does, so until it does the chip keeps
 * reading `was`, the one the last turn named, and stays where the reader left
 * it. */
export function namedSession(
	was: NamedSession | null,
	link: string | null,
	within: { readonly kind: string; readonly reference: number } | null,
	waiting: boolean,
	parentDisplay?: DisplayStamp,
): NamedSession | null {
	if (link == null) return null;
	if (within?.kind === THREAD_KIND) {
		return { link, reference: within.reference, ...(parentDisplay == null ? {} : { parentDisplay }) };
	}
	return waiting ? was : null;
}

/** The turn a chip follows at `link`, and the session it ran in, by the
 * number its head links. The page asks for the session through the turn's
 * whole copy, so the turn is followed whole. */
export function sessionWanted(link: string, reference: number | null): { turn: Wanted; session: Wanted | null } {
	const turn: Wanted = { kind: TRANSCRIPT_KIND, link, depth: "whole", under: [] };
	return {
		turn,
		session: reference == null ? null : { ...turn, under: [{ number: reference, kind: THREAD_KIND }] },
	};
}

/** The turn at `link` as its whole copy holds it, the session it ran in,
 * and the session's state. `turn` is null until the turn's whole copy
 * arrives, and `thread` until the session's does, and stays null for one that
 * ended before the page asked. All are null for no link. */
export function useThread(
	link: string | null,
	chip?: { projection: PageProjection; conversation: string; poster: string },
): {
	turn: Transcript | null;
	session: Wanted | null;
	thread: Thread | null;
	turnPending: boolean;
	turnCalls: boolean;
	turnChildren?: DisplayStamp;
	threadChildren?: DisplayStamp;
} {
	const wanted = useMemo(() => link == null ? null : sessionWanted(link, null).turn, [link]);
	// The turn's own copy, never one kept from an earlier turn, since the
	// number a copy links its session by is only a way through that copy.
	const followed = useFollowing(wanted);
	const turnPending = wanted != null &&
		(followed == null || followed.phase === "asking" ||
			(followed.phase === "stopped" && followed.stopped === "opening"));
	const turnState = stateOf(followed);
	const turn = useMemo(() => turnState == null ? null : parseTranscript(turnState), [turnState]);
	const within = turn?.head.within ?? null;
	const named = useRef<NamedSession | null>(null);
	const previous = named.current;
	const previousVisible = (): boolean => {
		if (!turnPending || previous == null) return false;
		if (previous.link === link) return true;
		if (chip == null) return false;
		return chip.projection.api.getState().histories.get(chip.conversation)?.some((item) =>
			item.kind === "chat" && !item.withdrawn && sameName(item.from, chip.poster) &&
			item.links?.some(([kind, address]) => kind === TRANSCRIPT_KIND && address === previous.link)
		) ?? false;
	};
	const keepPrevious = useSyncExternalStore(
		chip?.projection.api.subscribe ?? noHistorySubscription,
		previousVisible,
		previousVisible,
	);
	named.current = namedSession(previous, link, within, keepPrevious, copyOf(followed)?.children);
	const at = named.current;
	const session = useMemo(() => at == null ? null : sessionWanted(at.link, at.reference).session, [
		at?.link,
		at?.reference,
	]);
	const threadFollow = useFollowing(session);
	const threadState = stateOf(threadFollow);
	const turnCalls = followed?.phase === "following" && followed.calls;
	return {
		turn,
		session,
		thread: threadState == null ? null : parseThread(threadState),
		turnPending,
		turnCalls,
		turnChildren: at?.parentDisplay,
		threadChildren: copyOf(threadFollow)?.children,
	};
}

/** The room thread word the turn at `link` ran in, from the session's own
 * state, or null before it arrives or when the session names none. */
export function useThreadWord(link: string | null): string | null {
	const { thread } = useThread(link);
	return thread == null ? null : thread.word;
}
