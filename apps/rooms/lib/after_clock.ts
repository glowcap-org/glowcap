// The one clock shape for work that runs after a while and can be called off.

/** A wait the page can call off. `after` runs `run` once after `ms` and
 * returns the function that cancels it. */
export interface AfterClock {
	after(ms: number, run: () => void): () => void;
}

/** The page's real timers. */
export const realTimers: AfterClock = {
	after(ms, run) {
		const timer = setTimeout(run, ms);
		return () => clearTimeout(timer);
	},
};
