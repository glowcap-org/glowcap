// Where the reader left each conversation this tab still holds.

import { applicationModule } from "../rust/application.ts";
import type { Left } from "./end_scroll.ts";

/** The reader's last place in recently visited conversations. One left at its
 * end is not held, so coming back to it shows the end. Closed
 * conversations leave this browser's store, so this recency bound prevents a
 * long-running tab from retaining one key for every conversation ever opened. */
export class ScrollMemory {
	readonly #positions = new Map<string, Left>();
	#limit: number | undefined;

	get size(): number {
		return this.#positions.size;
	}

	remember(key: string, position: Left | undefined): void {
		const limit = this.#limit ??= applicationModule().workspaceConversationLimit();
		// Refresh recency when leaving a conversation; Map.set alone preserves the old
		// insertion position and would evict an actively read conversation.
		this.#positions.delete(key);
		if (position == null) return;
		this.#positions.set(key, position);
		if (this.#positions.size <= limit) return;
		const oldest = this.#positions.keys().next().value;
		if (oldest !== undefined) this.#positions.delete(oldest);
	}

	recall(key: string): Left | undefined {
		const position = this.#positions.get(key);
		if (position === undefined) return undefined;
		this.#positions.delete(key);
		this.#positions.set(key, position);
		return position;
	}
}
