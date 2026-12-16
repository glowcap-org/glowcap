// Whether a change went through, read from the room's lines the page shows
// when it is decided: a line carrying the change's id is its copy.
import type { ManagedOperation } from "./operation.ts";

export class LineCopies {
	/** Whether the lines hold the copy of the change `id`. None until a page
	 * shows them. */
	#held: (id: string) => boolean = () => false;
	/** Read the lines from `held`, the page that shows them, until the
	 * returned stop. */
	read(held: (id: string) => boolean): () => void {
		this.#held = held;
		return () => {
			if (this.#held === held) this.#held = () => false;
		};
	}
	/** What the page knows of the change `id` as it decides: one that went
	 * through when the lines hold its copy, or else what its `receipt` says. */
	seen(id: string, receipt: Pick<ManagedOperation, "committed"> | undefined) {
		return this.#held(id) ? { committed: true } : receipt;
	}
}
