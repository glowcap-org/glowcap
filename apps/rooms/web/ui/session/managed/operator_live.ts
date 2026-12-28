// Keeps the operator's lists as their directory has them while a reader has
// them open. The directory holds one ask until its lists move past the
// revision the page shows, and the page then reads them again. Nothing is
// asked while the page is hidden, the lists are closed, or none are shown.

/** The least time from one reread a moving directory causes to the start of
 * the next, so a run of arrivals is read once. A reread that took longer
 * waits as long as it took, up to `OPERATOR_LIVE_RETRY_MS`, so a clock that
 * jumped during a reread never holds the lists still. */
export const OPERATOR_LIVE_GAP_MS = 3_000;
/** An answer that the lists stood, sooner than this, came from a directory
 * that held no ask. */
export const OPERATOR_LIVE_HELD_MS = 3_000;
/** How long a refused ask, or lists a reread left as they were, wait before
 * the directory is asked again. Lists shown meanwhile end the wait. */
export const OPERATOR_LIVE_RETRY_MS = 10_000;

export interface OperatorListsHeld {
	selection: string;
	revision: string;
}

export interface OperatorLiveDirectory {
	/** The lists shown, as the selection that returned them and their
	 * revision, or null when none are. */
	held(): OperatorListsHeld | null;
	/** The revision the lists moved to past `revision`, or null when they
	 * stood for as long as the directory holds an ask. */
	changedSince(revision: string): Promise<string | null>;
	/** Reads the lists again and settles once that read has. A refusal is
	 * its reader's to see and never this promise's. */
	reread(): Promise<void>;
	/** Says that the directory refused to be followed, and answers whether
	 * it said so. A refusal that was said is not said again until an ask is
	 * answered or lists are shown. */
	refused(error: unknown): boolean;
}

const CLOCK = {
	now: () => Date.now(),
	wait: (ms: number) => new Promise<void>((done) => setTimeout(done, ms)),
	seen: () => typeof document === "undefined" || document.visibilityState !== "hidden",
	onSeen(listener: () => void): () => void {
		if (typeof document === "undefined") return () => {};
		document.addEventListener("visibilitychange", listener);
		return () => document.removeEventListener("visibilitychange", listener);
	},
};

/** Follows the lists while a reader has them open. `arm` is called whenever
 * lists are shown, and `open` when a reader opens them, answering with how
 * they close. One ask is held at a time. An ask a closing reader leaves held
 * ends by itself, and a reader who opens the lists meanwhile is served by it. */
export function followOperatorLists(
	directory: OperatorLiveDirectory,
	clock: typeof CLOCK = CLOCK,
): { arm(): void; open(): () => void; followed(): boolean } {
	let readers = 0;
	let following = false;
	let reread = -Infinity;
	let gap = OPERATOR_LIVE_GAP_MS;
	let refusing = false;
	let shown = () => {};
	/** Waits out a retry, or until lists are shown. */
	const retry = () => Promise.race([clock.wait(OPERATOR_LIVE_RETRY_MS), new Promise<void>((done) => shown = done)]);
	const followed = () => readers > 0 && clock.seen();
	const wanted = () => followed() ? directory.held() : null;
	async function follow(): Promise<void> {
		try {
			for (let lists = wanted(); lists != null; lists = wanted()) {
				const { selection, revision } = lists;
				/** Whether the lists asked about are still the ones followed. */
				const still = () => {
					const now = wanted();
					return now != null && now.selection === selection && now.revision === revision;
				};
				let moved: string | null;
				const asked = clock.now();
				try {
					moved = await directory.changedSince(revision);
					refusing = false;
				} catch (error) {
					// A refusal about lists since replaced or closed is not said.
					if (!refusing && still()) refusing = directory.refused(error);
					// An ask over a link that ended waits for the next link, so a
					// refusal of any kind is asked again after the same wait.
					await retry();
					continue;
				}
				// A directory holds an ask its lists stand for. One that answers
				// sooner is asked no faster than a refusing one.
				if (moved == null && clock.now() - asked < OPERATOR_LIVE_HELD_MS) await retry();
				// Lists read since the ask are followed from their own revision.
				if (moved == null || !still()) continue;
				const due = reread + gap - clock.now();
				if (due > 0) await clock.wait(due);
				if (!still()) continue;
				const began = clock.now();
				await directory.reread();
				reread = clock.now();
				gap = Math.min(OPERATOR_LIVE_RETRY_MS, Math.max(OPERATOR_LIVE_GAP_MS, reread - began));
				if (still()) await retry();
			}
		} finally {
			following = false;
		}
	}
	/** Asks now, when no ask is held and lists are followed. */
	function resume(): void {
		shown();
		if (following || wanted() == null) return;
		following = true;
		void follow();
	}
	return {
		arm() {
			refusing = false;
			resume();
		},
		followed,
		open() {
			readers += 1;
			const unseen = clock.onSeen(resume);
			resume();
			return () => {
				readers -= 1;
				unseen();
			};
		},
	};
}
