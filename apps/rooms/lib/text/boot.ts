// The opening screen: what a reader is told while the page builds its peer.
//
// The status names the step that is taking time. A longer wait adds a quiet
// aside beside the mark until there is a delay to explain.

/** What the page is doing, in the order it does it. */
export type BootPhase = "peer" | "session" | "rooms";

/** The phase line. A reader tells a slow network from a stuck page by
 * watching it change. */
export const bootNote: Readonly<Record<BootPhase, string>> = {
	peer: "Starting Rooms in this browser…",
	session: "Opening your session…",
	rooms: "Finding your rooms…",
};

/** The note line once the wait has a reason. The caller shows the reason
 * under this line. */
export const bootStillOpening = "Still opening. The server may still be building this page…";
/** The same line on a page a static host serves: nothing is building, so the
 * one thing that changes it is a reload. */
export const bootStillOpeningStatic = "Still opening. Reloading is worth a try.";
/** Why the screen is still up while this page's own code has not arrived.
 * The browser's words for it follow in parentheses. */
export function bootCodeMissing(cause: string): string {
	return `Part of this page hasn't arrived yet (${cause}).`;
}
