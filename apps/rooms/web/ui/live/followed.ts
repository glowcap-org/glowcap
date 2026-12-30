// What a live view reads from the objects the page follows for it.
import type { Copy, DisplayStamp, Followed, Wanted } from "../session/managed/following.ts";

/** Keep the parent display bound to a nested object chosen by the reader. */
export function selectedFrom(wanted: Wanted, selected: DisplayStamp | undefined): Wanted {
	const last = wanted.under.at(-1);
	return selected == null || last == null ? wanted : {
		...wanted,
		under: [...wanted.under.slice(0, -1), { ...last, selected }],
	};
}

export function copyOf(followed: Followed | null): Copy | null {
	return followed?.phase === "following" || followed?.phase === "stopped" ? followed.copy : null;
}

/** Whether the page has yet to hear a first answer about the object. */
export function unanswered(followed: Followed | null): boolean {
	return followed == null || followed.phase === "asking" ||
		(followed.phase === "stopped" && followed.stopped === "opening");
}
