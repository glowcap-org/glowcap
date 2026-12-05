/**
 * A scroll pass that waits for the layout to settle, held so the conversation
 * it was started for can take it back. The pass is armed by `arm`, which runs
 * its argument later and returns the function that cancels it. Starting a pass
 * replaces the one pending, and a pass that has run has nothing left to cancel.
 */
export class PendingPass {
	readonly #arm: (run: () => void) => () => void;
	#cancel: (() => void) | null = null;
	constructor(arm: (run: () => void) => () => void) {
		this.#arm = arm;
	}
	start(run: () => void): void {
		this.cancel();
		this.#cancel = this.#arm(() => {
			this.#cancel = null;
			run();
		});
	}
	cancel(): void {
		const cancel = this.#cancel;
		this.#cancel = null;
		cancel?.();
	}
}

/** Runs the pass at the next animation frame. */
export function onNextFrame(run: () => void): () => void {
	const frame = requestAnimationFrame(run);
	return () => cancelAnimationFrame(frame);
}

/** Runs the pass after `ms` milliseconds. */
export function afterDelay(ms: number): (run: () => void) => () => void {
	return (run) => {
		const timer = setTimeout(run, ms);
		return () => clearTimeout(timer);
	};
}
