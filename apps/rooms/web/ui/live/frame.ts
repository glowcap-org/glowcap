// What a followed object looks like, decided once for every kind and both
// sizes of drawing. The store says whether the object is being followed, has
// stopped, or was refused. This turns that into one of four things to draw,
// and the line and the opened view only choose how each is drawn. A control
// is drawn only for a copy whose hold calls one.
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import { livePaused, liveRefused, liveUndialed, liveUnreachable, liveUnread } from "../../../lib/text/live.ts";
import type { Copy, Followed, StopWord } from "../session/managed/following.ts";
import type { LiveCall, LiveKind, LiveLineReading, LiveReading, LiveUnder } from "./kind.ts";

/** A frame of a whole reading by default, or of a line's reading as `Reading`. */
export type Frame<Reading extends LiveLineReading = LiveReading> =
	/** Nothing is known yet, so a place is held. */
	| { readonly form: "waiting" }
	/** A reading. `note` says why it may be out of date, and `retry` offers asking again. */
	| {
		readonly form: "reading";
		readonly reading: Reading;
		readonly dim: boolean;
		readonly note: string | null;
		readonly retry: boolean;
	}
	/** Only words: why there is nothing to draw, and whether asking again may help. */
	| { readonly form: "note"; readonly note: string; readonly retry: boolean }
	/** The object is gone. A line with words of its own draws nothing, and
	 * one without, like an opened view, says so. */
	| { readonly form: "gone" };

const UNREADABLE: Extract<Frame, { form: "note" }> = { form: "note", note: managedText.followUnreadable, retry: false };

/** What a stop says, and whether asking again may help. */
interface Said {
	readonly note: string;
	readonly retry: boolean;
}

/** The stops a reader is told of, each in its own words: a host that
 * answered and refused is not one that did not answer, and neither is one
 * this session has no way to ask. Asking again is offered where it may
 * help. */
const SAID = {
	unreachable: { note: liveUnreachable, retry: true },
	refused: { note: liveRefused, retry: true },
	paused: { note: livePaused, retry: true },
	undialed: { note: liveUndialed, retry: false },
	retired: { note: liveUnread, retry: false },
} satisfies Partial<Record<StopWord, Said>>;

/** The problem a reader can see before the first copy arrives. */
export function followProblem(followed: Followed | null): Said | null {
	if (followed?.phase === "refused") return refusal(followed.reason);
	if (followed?.phase !== "stopped") return null;
	const words: Partial<Record<StopWord, Said>> = SAID;
	return words[followed.stopped] ?? null;
}

function refusal(reason: string): Said {
	return { note: reason, retry: true };
}

/** Whether `followed` stopped at a copy for a cause that may leave it out of
 * date, which every view draws dimmed: the stops a reader is told of. */
export function staleStop(followed: Followed | null): boolean {
	return followed?.phase === "stopped" && followed.stopped in SAID;
}

/** A copy the follow stopped at, with what its stop says when the copy may
 * be out of date. What was opened beneath it may still run, so it is still
 * reached. */
function stale<Reading extends LiveLineReading>(
	kind: LiveKind<Reading>,
	copy: Copy,
	said: Said | null,
	under: LiveUnder | null,
): Frame<Reading> {
	const reading = kind.read(copy.state, null, under, true);
	return reading == null
		? UNREADABLE
		: { form: "reading", reading, dim: said != null, note: said?.note ?? null, retry: said?.retry ?? false };
}

/** The frame for `followed`, reading its copy with `kind`. Null is no answer
 * yet. `call` is how the view calls a control of a copy whose hold calls one,
 * and `under` how it reaches what was opened beneath the object. */
export function frameOf<Reading extends LiveLineReading>(
	kind: LiveKind<Reading>,
	followed: Followed | null,
	call: LiveCall,
	under: LiveUnder | null = null,
	readOnly = false,
): Frame<Reading> {
	if (followed == null) return { form: "waiting" };
	switch (followed.phase) {
		case "asking":
			return { form: "waiting" };
		case "following": {
			const reading = kind.read(followed.copy.state, followed.calls && !readOnly ? call : null, under, readOnly);
			return reading == null ? UNREADABLE : { form: "reading", reading, dim: false, note: null, retry: false };
		}
		case "refused":
			return { form: "note", ...refusal(followed.reason) };
		case "stopped": {
			const { stopped, copy } = followed;
			switch (stopped) {
				case "gone":
					return { form: "gone" };
				// A closed object reads as it ended. One whose host is not asked
				// yet is still being asked for, so its place is held, or the copy
				// it had stays as it was.
				case "closed":
				case "opening":
					if (copy != null) return stale(kind, copy, null, under);
					return { form: stopped === "closed" ? "gone" : "waiting" };
				default: {
					const said = SAID[stopped];
					return copy == null ? { form: "note", ...said } : stale(kind, copy, said, under);
				}
			}
		}
	}
}
