import { claimWithin, Unanswered } from "./deadline.ts";

type Waiter<Route extends object> = {
	route: Route;
	resolve: () => void;
	reject: (reason: unknown) => void;
	timer: ReturnType<typeof setTimeout>;
	signal: AbortSignal;
	abort: () => void;
};

function abortReason(signal: AbortSignal): unknown {
	return signal.reason ?? new Error("the directory connection ended");
}

/** Serialize route-sensitive handoff redemption without turning one stalled
 * directory into unbounded retained work. Redeems through one route may run
 * together. A different route waits FIFO until the active batch ends, because
 * the browser signaling authority can name exactly one directory at a time. */
export class RedeemRouteCoordinator<Route extends object> {
	#route: Route | null = null;
	#active = 0;
	readonly #waiting: Waiter<Route>[] = [];

	constructor(
		readonly maxOutstanding: number,
		readonly waitMs: number,
	) {
		if (!Number.isSafeInteger(maxOutstanding) || maxOutstanding < 1) {
			throw new Error("a redeem coordinator needs a positive outstanding-work bound");
		}
		if (!Number.isSafeInteger(waitMs) || waitMs < 1) {
			throw new Error("a redeem coordinator needs a positive wait deadline");
		}
	}

	/** The sole directory whose redeems are active, or null when none are. */
	current(): Route | null {
		return this.#route;
	}

	/** Queue admission has its own deadline. Claiming starts only after admission,
	 * while the route remains held until the underlying redeem actually ends. */
	async claimWithin<T>(
		route: Route,
		signal: AbortSignal,
		operation: () => Promise<T>,
		options: { what: string; timeoutMs: number; abandon: (late: T) => void },
	): Promise<T> {
		await this.#enter(route, signal);
		// Closing the directory cancels the caller's claim. It cannot recall
		// a send, so the underlying operation owns the route through settlement.
		return await claimWithin(
			this.#redeem(signal, operation),
			options.what,
			options.timeoutMs,
			options.abandon,
			signal,
		);
	}

	async #redeem<T>(signal: AbortSignal, operation: () => Promise<T>): Promise<T> {
		try {
			signal.throwIfAborted();
			return await operation();
		} finally {
			if (--this.#active === 0) this.#route = null;
			this.#drain();
		}
	}

	#canEnter(route: Route): boolean {
		return this.#route === null || this.#route === route;
	}

	#activate(route: Route): void {
		this.#route = route;
		this.#active++;
	}

	#enter(route: Route, signal: AbortSignal): Promise<void> {
		if (signal.aborted) return Promise.reject(abortReason(signal));
		if (this.#active + this.#waiting.length >= this.maxOutstanding) return this.#full();
		// Once somebody is queued, new work waits behind them even when it shares
		// the active route. Otherwise a busy directory could starve every other one.
		if (this.#waiting.length === 0 && this.#canEnter(route)) {
			this.#activate(route);
			return Promise.resolve();
		}
		return new Promise((resolve, reject) => {
			const waiter: Waiter<Route> = {
				route,
				resolve,
				reject,
				signal,
				abort: () => this.#refuse(waiter, abortReason(signal)),
				timer: setTimeout(
					() =>
						this.#refuse(
							waiter,
							new Unanswered("a direct introduction waited too long for its redeem route"),
						),
					this.waitMs,
				),
			};
			this.#waiting.push(waiter);
			signal.addEventListener("abort", waiter.abort, { once: true });
		});
	}

	#full(): Promise<never> {
		return Promise.reject(
			new Error(`the browser may hold at most ${this.maxOutstanding} direct handoff redeems at once`),
		);
	}

	#refuse(waiter: Waiter<Route>, reason: unknown): void {
		const at = this.#waiting.indexOf(waiter);
		if (at < 0) return;
		this.#waiting.splice(at, 1);
		this.#retire(waiter);
		waiter.reject(reason);
		this.#drain();
	}

	#retire(waiter: Waiter<Route>): void {
		clearTimeout(waiter.timer);
		waiter.signal.removeEventListener("abort", waiter.abort);
	}

	#drain(): void {
		while (this.#waiting.length > 0) {
			const waiter = this.#waiting[0];
			if (!this.#canEnter(waiter.route)) return;
			this.#waiting.shift();
			this.#retire(waiter);
			if (waiter.signal.aborted) {
				waiter.reject(abortReason(waiter.signal));
				continue;
			}
			this.#activate(waiter.route);
			waiter.resolve();
		}
	}
}
