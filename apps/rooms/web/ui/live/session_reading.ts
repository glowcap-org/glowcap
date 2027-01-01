// The standing session and its newest turn as a chip reads them. The
// browser follows a room's standing publication directly, or a turn's link
// in a conversation that has no standing publication.
import { useMemo } from "react";
import { THREAD_KIND } from "../../../lib/generated/application_data.ts";
import { parseThread, type Thread } from "../../../lib/live/thread.ts";
import { parseTranscript } from "../../../lib/live/transcript.ts";
import { useRoomsStore } from "../state/use_state.ts";
import type { DisplayStamp, Wanted } from "../session/following.ts";
import { useFollowed } from "../session/context.tsx";
import { copyOf } from "./followed.ts";
import { staleStop } from "./frame.ts";
import type { LiveLineKind, LiveLineReading } from "./kind.ts";
import { stateOf, useThread } from "./session_thread.ts";
import { type Waits, waitsOf } from "./transcript/waiting.ts";

/** `stamp` as one object for as long as it names one display, since each copy
 * that arrives carries a stamp of its own. */
function useStamp(stamp: DisplayStamp | undefined): DisplayStamp | undefined {
	const generation = stamp?.generation;
	const token = stamp?.token;
	return useMemo(() => generation == null || token == null ? undefined : { generation, token }, [generation, token]);
}

/** The session a bot's newest turn ran in, how its newest turn stands, and,
 * while it waits, on what and the turn whole as its record opens it
 * (`asking`). `calls` says the reader's hold calls the turn's controls, which
 * answering a request by its control needs. `stale` says the newest turn's
 * copy is the last one known, as a dimmed card says (`frame.ts`). */
export function useSessionReading(
	link: string,
	conversation: string,
	poster: string,
	word: string | null | undefined,
	transcriptLine: LiveLineKind | null,
): {
	wanted: Wanted | null;
	turnPending: boolean;
	thread: Thread | null;
	newest: LiveLineReading | null;
	stale: boolean;
	waits: Waits | null;
	asking: Wanted | null;
	calls: boolean;
	turnChildren?: DisplayStamp;
	threadChildren?: DisplayStamp;
} {
	const store = useRoomsStore();
	const viaTurn = useThread(word === undefined ? link : null, { store, conversation, poster });
	const standing = useMemo<Wanted | null>(
		() => word === undefined ? null : { kind: THREAD_KIND, link, depth: "whole", under: [] },
		[link, word],
	);
	const follow = useFollowed(standing);
	const copy = copyOf(follow);
	const session = standing ?? viaTurn.session;
	const state = copy?.state ?? null;
	const opened = useMemo(() => state == null ? null : parseThread(state), [state]);
	const thread = standing == null ? viaTurn.thread : opened?.word === word ? opened : null;
	const turnPending = standing == null ? viaTurn.turnPending : follow == null || follow.phase === "asking";
	const turnChildren = useStamp(viaTurn.turnChildren);
	const threadChildren = useStamp(standing == null ? viaTurn.threadChildren : copy?.children);
	const last = thread?.turns.at(-1) ?? null;
	const lastNumber = last?.transcript.reference ?? null;
	const lastKind = last?.transcript.kind ?? null;
	const newest = useMemo<Wanted | null>(
		() =>
			session == null || lastNumber == null || lastKind == null
				? null
				: { ...session, depth: "brief", under: [...session.under, { number: lastNumber, kind: lastKind }] },
		[session, lastNumber, lastKind],
	);
	const newestFollow = useFollowed(newest);
	const newestState = stateOf(newestFollow);
	const reading = newestState == null || transcriptLine == null ? null : transcriptLine.read(newestState, null, null);
	const waiting = reading?.progress === "waiting";
	const asking = useMemo<Wanted | null>(() => newest == null || !waiting ? null : { ...newest, depth: "whole" }, [
		newest,
		waiting,
	]);
	const askingFollow = useFollowed(asking);
	const askingState = stateOf(askingFollow);
	const calls = askingFollow?.phase === "following" && askingFollow.calls;
	const asked = askingState == null ? null : parseTranscript(askingState);
	return {
		wanted: session,
		turnPending,
		thread,
		newest: reading,
		stale: staleStop(newestFollow),
		waits: asked == null ? null : waitsOf(asked),
		asking,
		calls,
		turnChildren,
		threadChildren,
	};
}
