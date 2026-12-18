// The session's changes as the page hears of them: a count that rises with
// each one, the listeners told of each, and the waits that end at the next.
// A wait asked after the session stopped, or for a count already passed, ends
// at once, so no loop sleeps through the change it was waiting for.

export class Changes {
	readonly #listeners = new Set<() => void>();
	readonly #waiters = new Set<() => void>();
	readonly #stopped: () => boolean;
	readonly #report: (error: unknown) => void;
	#count = 0;
	/** `stopped` says whether the session has stopped. `report` takes what a
	 * listener throws, so the listeners after it are still told. */
	constructor(stopped: () => boolean, report: (error: unknown) => void) {
		this.#stopped = stopped;
		this.#report = report;
	}
	/** How many changes there have been. */
	get count(): number {
		return this.#count;
	}
	get listeners(): number {
		return this.#listeners.size;
	}
	get waiters(): number {
		return this.#waiters.size;
	}
	subscribe = (listener: () => void): () => void => {
		this.#listeners.add(listener);
		return () => this.#listeners.delete(listener);
	};
	/** Count a change, end every wait, and tell every listener. */
	changed(): void {
		this.#count++;
		for (const wake of this.#waiters) wake();
		this.#waiters.clear();
		for (const listener of this.#listeners) {
			try {
				listener();
			} catch (error) {
				this.#report(error);
			}
		}
	}
	/** Resolve at the change after `count`, or when `signal` aborts, which
	 * leaves no waiter behind. */
	wait(count: number, signal?: AbortSignal): Promise<void> {
		if (this.#stopped() || count !== this.#count || signal?.aborted) return Promise.resolve();
		return new Promise<void>((resolve) => {
			if (!signal) {
				this.#waiters.add(resolve);
				return;
			}
			const wake = () => {
				this.#waiters.delete(wake);
				signal.removeEventListener("abort", wake);
				resolve();
			};
			this.#waiters.add(wake);
			signal.addEventListener("abort", wake, { once: true });
		});
	}
	/** Forget every listener and wait, once the session has closed. */
	clear(): void {
		this.#listeners.clear();
		this.#waiters.clear();
	}
}
