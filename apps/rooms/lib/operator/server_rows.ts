/** One named object the inspect capability can see. */
export interface DiagnosticRow {
	kind: string;
	name: string;
	note: string;
}

/** One transport seat, as the admin capability reports it: the server's
 * catalog entry (name, description, an optional reference page, what an `up`
 * may carry) plus its live state. The server names the set, so an operator
 * surface renders whatever arrives instead of keeping a copy. */
export interface ListenerRow {
	transport: string;
	description: string;
	/** A page that explains the technology, or empty. */
	reference: string;
	/** What the reference explains, as link text. Empty exactly when
	 * `reference` is. */
	referenceName: string;
	/** The knobs this seat's `up` accepts: name, value shape, and what a
	 * blank field means in the server's words. */
	takes: { name: string; kind: "host" | "port" | "url"; hint: string }[];
	/** Why an `up` would refuse, or empty. */
	unavailable: string;
	/** The live listener's number, or null while down. */
	id: number | null;
	/** The live listener's dialable locator, or null while down. */
	locator: string | null;
	/** Whether this is the listener whose locator the server announced, the one
	 * the web relay dials and the one `down` refuses to take. */
	serving: boolean;
}
