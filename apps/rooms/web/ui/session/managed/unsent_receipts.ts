// What each change the session never sent asked, for a receipt this page holds
// no request for, as after a reload. The recovery card names the change from
// it before anyone lets it go.

/** What a change asked, as the session keeps it. */
type Intent = readonly unknown[] | Record<string, unknown>;

/** One intent per unsent receipt the session listed at startup, until its
 * change ends. */
export class UnsentReceipts {
	readonly #intents = new Map<string, Intent>();
	/** The session lists `id` as never sent, asking `intent`. */
	note(id: string, intent: Intent): void {
		this.#intents.set(id, intent);
	}
	/** Whether the session listed `id` as never sent, and it has not ended. */
	has(id: string): boolean {
		return this.#intents.has(id);
	}
	/** The change `id` ended. */
	forget(id: string): void {
		this.#intents.delete(id);
	}
	/** Each unsent change, with what it asked. */
	entries(): IterableIterator<[string, Intent]> {
		return this.#intents.entries();
	}
}
