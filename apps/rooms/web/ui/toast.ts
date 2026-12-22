// What a toast says, how it is classed, and how long it stands.

export type ToastKind = "success" | "failure" | "warning";

export interface ToastNotice {
	id: number;
	kind: ToastKind;
	text: string;
	/** How many times this notice has been raised while it stood. */
	raised: number;
}

/** The least time each kind stands. A success confirms what the reader just
 * did. A failure or a warning is news, so it waits for an eye that was
 * elsewhere. */
const LEAST_MS: Record<ToastKind, number> = { success: 4000, warning: 7000, failure: 7000 };
/** Time to find a notice, then to read each character of it. */
const NOTICE_MS = 1500;
const CHARACTER_MS = 60;
/** The stack folds a longer text behind its own control, so more time buys
 * nothing. */
const MOST_MS = 12_000;

/** How long a notice stands before it leaves on its own. */
export function toastTime(kind: ToastKind, text: string): number {
	return Math.min(MOST_MS, Math.max(LEAST_MS[kind], NOTICE_MS + text.length * CHARACTER_MS));
}
