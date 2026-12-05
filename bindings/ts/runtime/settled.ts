/** Resolves when `promise` settles, whichever way. For a promise whose owner
 * reads its outcome elsewhere: a waiter that needs only the moment of
 * settlement, or a holder that must not leave it unhandled before the owner
 * joins. */
export function settled(promise: Promise<unknown>): Promise<void> {
	// tolerant: the owner holds this same promise and reads its rejection there.
	return promise.then(ignore, ignore);
}

/** One shared handler, so a call allocates only the promise `then` returns. */
function ignore(): void {}
