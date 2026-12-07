// An act a reader performs on an agent's turn or session from its view: a
// line in the conversation, in the bot's thread in a room, that every member
// reads. It names the object by the link the view's line carries (`place.ts`),
// never by the link this page follows it through. A reader whose copy holds
// the object's own control calls that instead (`control.tsx`).
import { createContext, useContext, useEffect } from "react";
import { distinctNames } from "../../../lib/limits.ts";
import type { Transcript } from "../../../lib/live/transcript.ts";
import { liveAnswerUnconfirmed, liveStopUnconfirmed } from "../../../lib/text/live_opened.ts";
import { actBody, type LineAct } from "../../../lib/room/thread_line.ts";
import { useAsyncAction } from "../async_action.ts";
import { RoomsSessionContext } from "../controller/session.ts";
import { useConversationPosting } from "../hooks.ts";
import { useThreadWord } from "./session_thread.ts";
import type { ControlPress } from "./control.tsx";
import { type LivePlace, useLivePlace } from "./place.ts";

/** Inline cards hold an action's follow while they are near the viewport. */
export const ActAvailable = createContext(true);

const CONFIRMATION_MS = 10_000;

/** The post confirms delivery of a line. Only a later copy of the turn can
 * confirm that the bot acted on it. Losing the control ends this wait. */
export function waitForActConfirmation(
	signal: AbortSignal,
	verb: "answer" | "stop",
	ms = CONFIRMATION_MS,
): Promise<string | void> {
	if (signal.aborted) return Promise.resolve();
	return new Promise((resolve) => {
		const cancel = () => {
			clearTimeout(timer);
			resolve();
		};
		const timer = setTimeout(() => {
			signal.removeEventListener("abort", cancel);
			resolve(verb === "answer" ? liveAnswerUnconfirmed : liveStopUnconfirmed);
		}, ms);
		signal.addEventListener("abort", cancel, { once: true });
	});
}

/** The members whose lines asked the turn `transcript` records. */
export function askersOf(transcript: Transcript): string[] {
	return distinctNames(transcript.entries.flatMap((entry) => entry.said == null ? [] : [entry.said.from]));
}

/** A room asks through its exact posting seat. A direct conversation
 * names the other peer through its own route. */
export function askedBy(askers: readonly string[] | undefined, place: LivePlace | null): boolean {
	if (place == null) return false;
	if (place.room == null) return true;
	return place.seatAuthor != null && (askers?.includes(place.seatAuthor) ?? false);
}

/** Whether the reader at `place` asked the turn `transcript` records. */
export function askedTurn(transcript: Transcript, place: LivePlace | null): boolean {
	return askedBy(transcript.head.room_askers, place);
}

/** The head carries the turn's askers even in a brief copy. */
export function useAsked(transcript: Transcript, enabled: boolean): boolean {
	const place = useLivePlace();
	const available = useContext(ActAvailable);
	return available && enabled && askedTurn(transcript, place);
}

/** The press that posts `verb` on the view's object as an act, with the body
 * `body` makes of what the control takes, or null when the reader may not:
 * `allowed` says no, or the view stands under no line in a conversation. */
export function useAct(
	verb: LineAct["verb"],
	allowed: boolean,
	body: (taken: string) => string = (taken) => taken,
): ControlPress | null {
	const place = useLivePlace();
	const session = useContext(RoomsSessionContext);
	const available = useContext(ActAvailable);
	const canPost = useConversationPosting(place?.conv);
	const active = available && allowed && canPost;
	// In a room the act names the thread the turn ran in, which the session's
	// own state holds, so it stands once that state arrives.
	const linkedWord = useThreadWord(active && place?.room != null && place.thread == null ? place.line ?? null : null);
	const word = place?.thread ?? linkedWord;
	const conv = place?.conv;
	const line = place?.line;
	const ready = active && session != null && conv != null && line != null && (place?.room == null || word != null);
	const press = useAsyncAction(async (signal, taken: string) => {
		if (!ready) return;
		await session.act(conv, { on: line, verb, body: actBody(body(taken)) }, word);
		if (verb !== "set") return await waitForActConfirmation(signal, verb);
	});
	// The question closing or the turn stopping withdraws its control. A
	// change of target also ends the old wait while the view remains mounted.
	useEffect(() => {
		press.clear();
		return press.cancel;
	}, [press, ready, session, conv, line, verb, word]);
	return ready ? press : null;
}
