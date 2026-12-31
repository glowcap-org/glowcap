// Which session this tab has open. The Rust application keeps the saved
// choice, and nothing here writes it.
import type { OpenSessionKind } from "../../../lib/rooms_state.ts";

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
