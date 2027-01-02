// What a view last drew. A view that scrolls out of range stops following,
// and the store then answers nothing, so the view keeps drawing what it
// last had: its height stays the same and nothing flickers when it returns.
// What it keeps calls no control, since no hold follows it.
import { useState } from "react";
import type { Followed } from "../session/following.ts";

/** `last` as a drawing no hold follows, which calls no control. */
function unheld(last: Followed | null): Followed | null {
	return last?.phase === "following" && last.calls ? { ...last, calls: false } : last;
}

/** What to draw when the store now says `now` and the view last drew `last`.
 * A first ask keeps the drawing already there, unless that was a refusal,
 * which the ask is meant to replace. */
export function kept(last: Followed | null, now: Followed | null): Followed | null {
	if (now == null) return unheld(last);
	if (now.phase === "asking" && last != null && last.phase !== "refused") return unheld(last);
	return now;
}

/** `kept`, remembering what it answered. */
export function useKept(now: Followed | null): Followed | null {
	const [last, setLast] = useState(now);
	const drawn = kept(last, now);
	if (last !== drawn) setLast(drawn);
	return drawn;
}
