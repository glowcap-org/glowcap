// What a Rooms server is called where a person chooses or changes one.

/** A server named the way a person typed it: its host, and its path when it
 * lives below the root. */
export function serverName(base: string): string {
	const url = new URL(base);
	return url.pathname === "/" ? url.host : url.host + url.pathname.replace(/\/$/, "");
}
