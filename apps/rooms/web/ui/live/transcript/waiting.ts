// How a turn that waits on a person says so to this reader. A question is
// the turn's askers' to answer, and an approval its operator's, whose copy
// holds the request's control. The reader who can answer reads that the turn
// waits for them. Everyone else reads whom it waits for: the askers by name,
// for a question, and the bot's operator, for an approval.
import {
	liveProgressWords,
	liveWaitingOnAskers,
	liveWaitingOnOperator,
	liveWaitingOnOriginalAsker,
	liveWaitingOnYou,
} from "../../../../lib/text/live.ts";
import { useContext, useMemo } from "react";
import { sameName } from "../../../../lib/limits.ts";
import { openRequest, parseTranscript, QUESTION, type Transcript } from "../../../../lib/live/transcript.ts";
import type { Opened, Wanted } from "../../session/managed/following.ts";
import { useConversationPosting } from "../posting.ts";
import { ActAvailable, askedBy, askersOf } from "../act.ts";
import { type LivePlace, useLivePlace } from "../place.ts";
import { useFollowed } from "../../session/managed/context.tsx";
import { useThread } from "../session_thread.ts";

/** What a waiting turn waits on: whether its open request is a question,
 * whether the reader's copy holds that request's control, and the members
 * who asked the turn. */
export interface Waits {
	readonly question: boolean;
	readonly control: boolean;
	readonly askers: readonly string[];
	readonly roomAskers?: readonly string[];
}

/** What `transcript` waits on, or null while no request of it is open. The
 * askers are read from the lines that asked it, which only a whole copy
 * holds. */
export function waitsOf(transcript: Transcript, calls = true): Waits | null {
	const entry = transcript.entries.findLast((entry) => openRequest(entry) != null);
	const request = entry == null ? null : openRequest(entry);
	if (entry == null || request == null) return null;
	return {
		question: entry.label === QUESTION,
		control: calls && request.control != null,
		askers: askersOf(transcript),
		roomAskers: transcript.head.room_askers,
	};
}

/** Read the request and the call authority held through its session. */
export function useTurnRequest(parent: Wanted | null, turn: Opened): Waits | null {
	const { number, kind } = turn;
	const wanted = useMemo<Wanted | null>(
		() => parent == null ? null : { ...parent, depth: "whole", under: [...parent.under, { number, kind }] },
		[parent, number, kind],
	);
	const followed = useFollowed(wanted);
	if (followed?.phase !== "following") return null;
	const transcript = parseTranscript(followed.copy.state);
	return transcript == null ? null : waitsOf(transcript, followed.calls);
}

/** Whether the reader at `place` answers a question, which they do when they
 * asked the turn. */
export function answersQuestion(waits: Waits, place: LivePlace | null): boolean {
	return waits.question && askedBy(waits.roomAskers, place);
}

/** Whether the turn waits on the reader at `place`: for their answer to a
 * question they asked, or for the control their copy holds. */
export function waitsOnReader(waits: Waits | null, place: LivePlace | null): boolean {
	return waits != null && (waits.control || answersQuestion(waits, place));
}

/** How a waiting turn stands for the reader at `place`, in the words its
 * status says. */
export function waitingSaid(waits: Waits | null, place: LivePlace | null, notice?: string): string {
	if (waits == null) return notice ?? liveProgressWords.waiting;
	if (waitsOnReader(waits, place)) return liveWaitingOnYou;
	if (!waits.question) return liveWaitingOnOperator;
	if (
		place?.room != null && place.seatAuthor != null &&
		waits.askers.some((asker) => sameName(asker, place.reader))
	) return liveWaitingOnOriginalAsker;
	return waits.askers.length > 0 ? liveWaitingOnAskers(waits.askers) : liveProgressWords.waiting;
}

/** How the turn waits, while `waiting`, for this view's reader, in words and
 * whether it waits on them. The whole copy of the turn the view's line links
 * holds the lines that asked it, so it answers when it is the turn that waits.
 * The view’s own copy supplies the request and wait reason while it loads. */
export function useWaiting(
	transcript: Transcript,
	calls: boolean,
	waiting: boolean,
	readOnly = false,
): { said: string; onReader: boolean } {
	const place = useLivePlace();
	const acts = useContext(ActAvailable);
	const canPost = useConversationPosting(place?.conv);
	const at = !readOnly && (calls || acts) && (place?.conv == null || canPost) ? place : null;
	const { turn, turnCalls } = useThread(waiting && !readOnly ? place?.line ?? null : null);
	const waits = (turn == null ? null : waitsOf(turn, turnCalls)) ?? waitsOf(transcript, calls);
	const notice = waitingNotice(transcript.entries.at(-1));
	return { said: waitingSaid(waits, at, notice), onReader: waitsOnReader(waits, at) };
}

/** A producer's own wait explanation, when the waiting state has no request. */
export function waitingNotice(step: { label: string; title: string } | null | undefined): string | undefined {
	return step?.label === "notice" ? step.title : undefined;
}
