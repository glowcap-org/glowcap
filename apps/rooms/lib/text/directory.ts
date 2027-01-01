// A directory in words: how its connection reads, what it is called when it
// is the one this page came with, and what a surface says while the reader's
// access is paused. `web/ui/content/text.ts` composes these into the rows, captions,
// and foot lines.

/** What a surface says while this browser's access to the session is paused.
 * The session has stopped telling this browser what it holds, so the surface
 * has nothing to show. */
export const nothingWhilePaused = "Unavailable with this access.";

/** The wording of each connection phase. A sentence that names a phase
 * lowercases these, so a row and the card for the same directory agree. */
export const phaseConnected = "Connected";
export const phaseConnecting = "Connecting…";
export const phaseReconnecting = "Reconnecting…";
export const phaseDisconnected = "Not connected";

/** Why direct messages cannot run on a directory that is not live. */
export function dmBlockedWhile(phaseWord: string): string {
	return `Unavailable: this directory is ${phaseWord}`;
}

/** How a connected directory is reached, by the transport its connection runs
 * over. Encrypted means the bytes are encrypted to the directory's own key. */
export const routeClearKeyedRelay = "Through a relay, in the clear";
export const routeNoiseRelay = "Encrypted, through a relay";
export const routeIroh = "Encrypted, direct over iroh";
export const routeNoiseTcp = "Encrypted, over TCP";
export const routeClearKeyedTcp = "Over TCP to a named key, in the clear";
export const routeTcp = "Over TCP, in the clear";
export const routeOnion = "Over Tor";
/** The same route when this browser's bytes reach it through the Rooms server
 * it uses, which is every route a browser cannot open on its own. */
export function routeThroughServer(route: string): string {
	return `${route}, through the Rooms server`;
}

/** What the session's home directory is called wherever directories are named,
 * and the fallback word for a transport-less designator too long to say. */
export const homeDirectoryName = "your home directory";
/** Where a room lands while this page has no directory of its own: the field
 * says the reader chooses one rather than naming a home that does not exist. */
export const noDirectoryName = "a directory you choose";
export const peerFallback = "peer";

/** The foot's word once a directory has granted a name. */
export const footHere = "here";

/** The heading the log puts above a day's first message. */
export const dayToday = "Today";
export const dayYesterday = "Yesterday";

/** How this page tells someone what they typed will not fit. A name is held to
 * its length and a message to its UTF-8 bytes, so each caller says which. */
export function tooLong(noun: string, max: number, unit: "characters" | "bytes"): string {
	return `${noun} too long (max ${max} ${unit})`;
}

/** Why a line from somebody else cannot be shown. The page refuses it instead
 * of cutting it, since half a sentence can say the opposite. */
export const lineFromNameTooLong = "A message arrived under a name longer than any this app grants, so it isn’t here.";
export function lineTooLong(from: string): string {
	return `${from} sent a message longer than this app will show, so it isn’t here.`;
}

/** The composer's counter, once a line is within a fifth of its cap. */
export function bytesOver(over: number, roomCap: boolean): string {
	return `${over} bytes too long${roomCap ? " for this room" : ""}`;
}
export function bytesLeft(left: number): string {
	return `${left} bytes left`;
}
