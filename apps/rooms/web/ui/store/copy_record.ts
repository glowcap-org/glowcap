// The changes whose room copy reached the page, by the conversation the copy
// arrived in, newest last. A change only asks while the page holds it or the
// words it gave back, so each conversation keeps as many as its scrollback,
// and a busy conversation never pushes out another's.
import { MAX_SCROLLBACK } from "../limits.ts";

export class CopyRecord {
	/** Each conversation's copied changes, by operation id, newest last. */
	readonly #byConversation = new Map<string, Set<string>>();
	/** The conversation each copied change's copy arrived in. */
	readonly #conversation = new Map<string, string>();
	/** A line carrying the change `operation` arrived in the conversation `key`. */
	note(key: string, operation: string): void {
		this.#byConversation.get(this.#conversation.get(operation) ?? "")?.delete(operation);
		let held = this.#byConversation.get(key);
		if (held == null) this.#byConversation.set(key, held = new Set());
		held.add(operation);
		this.#conversation.set(operation, key);
		if (held.size <= MAX_SCROLLBACK) return;
		const [oldest] = held;
		held.delete(oldest);
		this.#conversation.delete(oldest);
	}
	/** Whether the room's copy of the change `operation` reached the page. */
	holds(operation: string): boolean {
		return this.#conversation.has(operation);
	}
}
