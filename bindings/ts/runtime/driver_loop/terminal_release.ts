import { GlowcapError, retainSecondaryFailure } from "../errors.ts";
import { deferFinalizerRetry, type FinalizerRetry } from "../finalizer_retry.ts";
import type { DriverReleaseOutcome } from "../internal/driver_failure.ts";

type ReleaseAttempt = () => DriverReleaseOutcome;
type ReleaseCommit = () => void | Promise<void>;
type RetryScheduler = (retry: FinalizerRetry) => void;

/** The last owner of a loop release refused after the loop became terminal.
 * One safe boundary claims one attempt; another refusal requeues the same
 * identity, while a consumed result commits wrapper retirement exactly once. */
export class TerminalDriverRelease {
	readonly failure: GlowcapError;
	readonly #attempt: ReleaseAttempt;
	readonly #commit: ReleaseCommit;
	readonly #schedule: RetryScheduler;
	readonly #retry: FinalizerRetry;
	#retirement: Promise<void> | undefined;
	#finished = false;
	#refusalRetained = false;

	constructor(
		failure: GlowcapError,
		attempt: ReleaseAttempt,
		commit: ReleaseCommit,
		initialOutcome?: DriverReleaseOutcome,
		schedule: RetryScheduler = deferFinalizerRetry,
	) {
		this.failure = failure;
		this.#attempt = attempt;
		this.#commit = commit;
		this.#schedule = schedule;
		this.#retry = () => this.#run();
		if (initialOutcome == null) this.#run();
		else this.#accept(initialOutcome);
	}

	/** Wrapper retirement, once a consumed release has started it. A refused
	 * release has none yet, so a later safe boundary can retry it. */
	get retirement(): Promise<void> | undefined {
		return this.#retirement;
	}

	#run(): void {
		if (this.#finished) return;
		try {
			this.#accept(this.#attempt());
		} catch (refusal) {
			this.#retainRefusal(refusal);
			this.#schedule(this.#retry);
		}
	}

	#retainRefusal(refusal: unknown): void {
		if (this.#refusalRetained) return;
		this.#refusalRetained = true;
		retainSecondaryFailure(this.failure, refusal);
	}

	#accept(outcome: DriverReleaseOutcome): void {
		const consumed = outcome.consumed;
		if (!consumed) {
			if (outcome.error !== null) this.#retainRefusal(outcome.error);
			this.#schedule(this.#retry);
			return;
		}
		this.#finished = true;
		if (outcome.error !== null) retainSecondaryFailure(this.failure, outcome.error);
		let completion: void | Promise<void>;
		try {
			completion = this.#commit();
		} catch (cleanup) {
			retainSecondaryFailure(this.failure, cleanup);
			return;
		}
		if (completion != null) {
			this.#retirement = completion.catch((cleanup) => {
				retainSecondaryFailure(this.failure, cleanup);
			});
		}
	}
}
