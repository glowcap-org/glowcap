/** Failure-cold retry authority for FFI releases refused from implicit
 * finalizers. A runtime boundary claims one finite batch; a callback that is
 * refused again re-enqueues itself for a later boundary rather than spinning. */

export type FinalizerRetry = () => void;

let pending = new Set<FinalizerRetry>();
let draining = false;

export function deferFinalizerRetry(retry: FinalizerRetry): void {
	pending.add(retry);
}

export function drainFinalizerRetries(): void {
	if (draining || pending.size === 0) return;
	// New refusals belong to the next pass. If a callback throws it may
	// already have consumed its handle. Keep only the untouched suffix.
	const claimed = pending.values();
	pending = new Set();
	draining = true;
	try {
		for (const retry of claimed) retry();
	} finally {
		draining = false;
		for (const retry of claimed) pending.add(retry);
	}
}

/** Package-internal recurring-evidence hook. */
export function pendingFinalizerRetryCount(): number {
	return pending.size;
}
