// Read workers retain their wrappers until they drain. Retirement stops new
// reads. The session closes its application before waiting for these workers.
import { LocalRefusal } from "../../../../../lib/text/failure.ts";
import { LOCAL_LIMITS } from "../changes/local_limits.ts";

/** Key sharing one in-flight read across concurrent callers asking for the
 * same subject at the same workspace revision. A revision change is a new
 * key, so a stale snapshot never answers a fresh read. */
export function revisionReadKey(kind: string, subject: unknown, revision: string | undefined): string {
	return JSON.stringify([kind, subject, revision]);
}

/** Key that never joins another in-flight read. A wrapper that cannot be
 * shared, a scoped Rust reader freed by its own caller, runs alone. */
export function privateReadKey(description: string): symbol {
	return Symbol(description);
}

export class ManagedReads {
	readonly #tasks = new Map<unknown, Promise<unknown>>();
	#available: PromiseWithResolvers<void> | undefined;
	#stopped = false;
	get active(): number {
		return this.#tasks.size;
	}
	run<T>(key: unknown, work: () => Promise<T>): Promise<T> {
		if (this.#stopped) return Promise.reject(new LocalRefusal("session-closed"));
		const existing = this.#tasks.get(key);
		if (existing != null) return existing as Promise<T>;
		if (this.#tasks.size >= LOCAL_LIMITS.reads) {
			return Promise.reject(new LocalRefusal("busy"));
		}
		const task = Promise.resolve().then(work).finally(() => {
			this.#tasks.delete(key);
			this.#wake();
		});
		this.#tasks.set(key, task);
		return task;
	}
	/** Wait for a local slot without retrying a refusal from the read itself. */
	async runWhenReady<T>(key: unknown, work: () => Promise<T>): Promise<T> {
		while (!this.#stopped && !this.#tasks.has(key) && this.#tasks.size >= LOCAL_LIMITS.reads) {
			this.#available ??= Promise.withResolvers<void>();
			await this.#available.promise;
		}
		return this.run(key, work);
	}
	#wake(): void {
		this.#available?.resolve();
		this.#available = undefined;
	}
	stop(): void {
		this.#stopped = true;
		this.#wake();
	}
	async close(): Promise<void> {
		this.stop();
		await Promise.allSettled(this.#tasks.values());
	}
}
