// An act a reader performs on an agent's turn or session from its view: a
// line in the conversation, in the bot's thread in a room, that every member
// reads. It names the object by the link the view's line carries (`place.ts`),
// never by the link this page follows it through. A reader whose copy holds
// the object's own control calls that instead (`control.tsx`).
import { liveAnswerRefused, liveSettingRefused, liveStopRefused } from "../../../lib/text/live.ts";
import { createContext, useContext, useEffect, useRef } from "react";
import { distinctNames } from "../../../lib/live/thread.ts";
import type { Transcript } from "../../../lib/live/transcript.ts";
import { liveAnswerUnconfirmed, liveSettingUnconfirmed, liveStopUnconfirmed } from "../../../lib/text/live_opened.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { actBody, type LineAct } from "../../../lib/room/thread_line.ts";
import { SurfaceShown, useAsyncAction } from "../async_action.ts";
import { RoomsSessionContext } from "../controller/session.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { useThreadWord } from "./session_thread.ts";
import type { ControlPress } from "./control.tsx";
import { type LivePlace, useLivePlace } from "./place.ts";
import { useConversationPosting } from "./posting.ts";

/** Inline cards hold an action's follow while they are near the viewport. */
export const ActAvailable = createContext(true);

const CONFIRMATION_MS = 10_000;
const unconfirmed: Record<LineAct["verb"], string> = {
	answer: liveAnswerUnconfirmed,
	stop: liveStopUnconfirmed,
	set: liveSettingUnconfirmed,
};

const refused: Record<LineAct["verb"], (why: string) => string> = {
	answer: liveAnswerRefused,
	stop: liveStopRefused,
	set: liveSettingRefused,
};

/** The post confirms delivery of a line. Only a later copy of the turn can
 * confirm an answer or Stop, and the session's setting shows its current
 * value. Losing the control ends this wait. */
export function waitForActConfirmation(
	signal: AbortSignal,
	verb: LineAct["verb"],
	ms = CONFIRMATION_MS,
	message = unconfirmed[verb],
): Promise<string | void> {
	if (signal.aborted) return Promise.resolve();
	return new Promise((resolve) => {
		const cancel = () => {
			clearTimeout(timer);
			resolve();
		};
		const timer = setTimeout(() => {
			signal.removeEventListener("abort", cancel);
			resolve(message);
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
 * `allowed` says no, or the view stands under no line in a conversation.
 * `onLate` hears that a refusal was said by a notice, its control gone. */
export function useAct(
	verb: LineAct["verb"],
	allowed: boolean,
	body: (taken: string) => string = (taken) => taken,
	{ confirms, confirmation, onLate }: {
		confirms?: (taken: string) => boolean;
		confirmation?: { ms: number; message: string };
		onLate?: () => void;
	} = {},
): ControlPress | null {
	const place = useLivePlace();
	const session = useContext(RoomsSessionContext);
	const available = useContext(ActAvailable);
	const canPost = useConversationPosting(place?.conv);
	const active = available && allowed && canPost;
	// The posting line already names its room thread, even while the first
	// turn is waiting for the provider and has no linked session yet.
	const knownWord = place?.thread ?? place?.lineThread;
	const linkedWord = useThreadWord(active && place?.room != null && knownWord == null ? place.line ?? null : null);
	const word = knownWord ?? linkedWord;
	const conv = place?.conv;
	const line = place?.line;
	const ready = active && session != null && conv != null && line != null && (place?.room == null || word != null);
	const drawn = useRef(ready);
	drawn.current = ready;
	const surface = useRef(true);
	surface.current = useContext(SurfaceShown);
	const target = useRef<string | null>(null);
	const current = useRef(confirms);
	const late = useLateRefusal(refused[verb]);
	const press = useAsyncAction(async (signal, taken: string) => {
		if (!ready || current.current?.(taken)) return;
		if (current.current != null) target.current = taken;
		try {
			await session.act(conv, { on: line, verb, body: actBody(body(taken)) }, word);
		} catch (error) {
			target.current = null;
			const draws = drawn.current && !signal.aborted;
			// With its control or its view gone, nothing draws the refusal. A view
			// that is covered draws it once it is back, and a notice says it now.
			if (!(draws && surface.current) && !current.current?.(taken)) late(refusalText(error));
			if (draws) throw error;
			if (!current.current?.(taken)) onLate?.();
			return;
		}
		if (current.current?.(taken)) {
			target.current = null;
			return;
		}
		if (verb !== "set" || current.current != null) {
			return await waitForActConfirmation(signal, verb, confirmation?.ms, confirmation?.message);
		}
	});
	// The turn stopping withdraws its control. A change of target also ends the
	// old wait while the view remains mounted. An answer waits on through a break
	// in the connection: the question is still open after it, and a control that
	// came back as if nothing was sent would send the answer twice.
	const asks = verb === "answer" || ready;
	const through = verb === "answer" ? null : word;
	useEffect(() => {
		press.clear();
		return () => {
			target.current = null;
			press.cancel();
		};
	}, [press, asks, session, conv, line, verb, through]);
	useEffect(() => {
		current.current = confirms;
		if (target.current == null || !confirms?.(target.current)) return;
		target.current = null;
		press.clear();
		press.cancel();
	}, [confirms, press]);
	return ready ? press : null;
}
