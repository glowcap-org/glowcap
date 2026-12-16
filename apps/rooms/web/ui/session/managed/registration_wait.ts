// Waiting for a directory registration a reach started. The wait ends on the
// session's report: the registration lands, or the session reports a failure
// for it once it was under way, and the press is given back with that
// failure's words. The page keeps no deadline of its own, because the session
// bounds every admission it sends and reports its outcome.
import type { DirId } from "../../directory.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { MembershipAnswers } from "./membership_answers.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";

/** A wait on the registration of directory `id`, watching the session's
 * reports from the moment it is made. Make it before the press that sends
 * anything, so a report that shows the registration under way and one that
 * shows it failing both reach it, however soon they arrive. */
export class RegistrationWait {
	readonly #reported = new AbortController();
	readonly #unsubscribe: () => void;
	#failure: Error | null = null;
	constructor(answers: MembershipAnswers, id: DirId) {
		let underWay = answers.failure(id) == null;
		this.#unsubscribe = answers.subscribe(() => {
			const failure = answers.failure(id);
			if (failure == null) underWay = true;
			else if (underWay && this.#failure == null) {
				this.#failure = failure;
				this.#reported.abort();
			}
		});
	}
	/** Wait for the registration once its row is committed. The row is the one
	 * the commit left in the session, so no read waits for a link. A report
	 * of a failure, after one that showed the registration under way, ends
	 * the wait with that failure. */
	async registered(
		after: Pick<ManagedRoomsSession, "current" | "directoryReported">,
		id: DirId,
		signal?: AbortSignal,
	): Promise<void> {
		const selected = after.current?.intent.directories.find((row) => row.id === id);
		if (signal?.aborted) return;
		if (selected == null) throw new LocalRefusal("directory-gone");
		const ended = AbortSignal.any(signal == null ? [this.#reported.signal] : [this.#reported.signal, signal]);
		await after.directoryReported(selected, ended);
		if (this.#failure != null) throw this.#failure;
	}
	[Symbol.dispose](): void {
		this.#unsubscribe();
	}
}
