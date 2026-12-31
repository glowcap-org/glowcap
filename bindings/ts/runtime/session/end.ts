/** Work can finish many times before the session ends. Keep only live
 * waits here. Racing every retry against a single pending promise would
 * retain a reaction per retry until release. */
export class SessionEnd {
	#waiting: Set<PromiseWithResolvers<void>> | undefined;
	#result: Error | null | undefined;

	finish(failure: Error | null = null): void {
		if (this.#result !== undefined) return;
		this.#result = failure;
		if (!this.#waiting) return;
		for (const wait of this.#waiting) {
			if (failure) wait.reject(failure);
			else wait.resolve();
		}
		this.#waiting = undefined;
	}

	async until(work: Promise<void>): Promise<void> {
		if (this.#result !== undefined) {
			const end = this.#result ? Promise.reject(this.#result) : Promise.resolve();
			return Promise.race([work, end]);
		}
		const waiting = this.#waiting ??= new Set();
		const end = Promise.withResolvers<void>();
		waiting.add(end);
		try {
			await Promise.race([work, end.promise]);
		} finally {
			waiting.delete(end);
		}
	}
}
