// Which session this tab has open. The Rust application keeps the saved
// choice, and nothing here writes it.

/** Which kind of session the browser remembers. */
export type OpenSessionKind =
	| { readonly kind: "none" }
	| { readonly kind: "local" }
	/** An attached session's link is null until the session first answers.
	 * `unread` is why the last read of it failed for a reason other than a lost
	 * connection, and how to read it again. A lost connection reads it again by
	 * itself over the next one. */
	| {
		readonly kind: "attached";
		readonly sturdyref: string | null;
		readonly unread?: { readonly failure: unknown; readonly readAgain: () => Promise<void> };
	};

/** The session elsewhere that this browser is attached to. */
export type AttachedSessionKind = Extract<OpenSessionKind, { kind: "attached" }>;

export class OpenSession {
	#current: OpenSessionKind = { kind: "none" };
	readonly #listeners = new Set<() => void>();
	readonly getSnapshot = (): OpenSessionKind => this.#current;
	readonly subscribe = (changed: () => void): () => void => {
		this.#listeners.add(changed);
		return () => this.#listeners.delete(changed);
	};
	set(current: OpenSessionKind): void {
		this.#current = current;
		for (const changed of this.#listeners) changed();
	}
}

/** Where opening a session failed: in this browser's own saved session, or
 * in the session another place serves, which this browser attaches to. */
export type OpenOrigin = "this-browser" | "attached";
