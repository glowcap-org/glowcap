// The read loop behind a direct session watch: one read in flight, the next
// after a wait that grows while reads fail.
import { LocalRefusal } from "../../../lib/text/failure.ts";
import type { LaterScheduler } from "../session/managed/following.ts";

export const AGAIN_MS = 5000;
/** The most a run of failed reads waits between tries. */
export const AGAIN_MOST_MS = 60_000;

/**
 * Reads now, and again after each read settles. A success waits `AGAIN_MS`. A
 * failure is reported and doubles the wait up to `AGAIN_MOST_MS`, and the next
 * success returns it. `session-unread` is the answer when the route or
 * generation changed under the read, and also while the link is away past its
 * recovery bound. Neither is reported or waited out here: the link's own
 * status shows an outage, and the wait on `ready` bounds the rate. The
 * returned function stops the loop.
 */
export function pollDirectThread(
	read: () => Promise<void>,
	later: LaterScheduler,
	report: (error: unknown) => void,
): () => void {
	let stopped = false;
	let cancelWait: (() => void) | null = null;
	let failures = 0;
	const load = async () => {
		try {
			await read();
			failures = 0;
		} catch (error) {
			if (!LocalRefusal.is(error, "session-unread")) {
				if (!stopped) report(error);
				failures += 1;
			}
		}
		// The first failed read waits as a success does, and each further one doubles.
		const wait = Math.min(AGAIN_MS * 2 ** Math.max(0, failures - 1), AGAIN_MOST_MS);
		if (!stopped) cancelWait = later(() => void load(), wait);
	};
	void load();
	return () => {
		stopped = true;
		cancelWait?.();
	};
}
