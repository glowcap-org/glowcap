// The session's membership reports as a press reads them: which rows and
// leaves fail now, and the answer to each act the person asked for. A row's
// retry and change, and a leave's retry and dismissal, each take the next
// generation from the session (`retryMembership`, `membershipChanged`,
// `retryLeave`, `dismissLeave`). Every report holds the latest generation it
// has answered for each row (`answered`) and for each leave
// (`leavesAnswered`), and the acts still under way on each. A press settles
// once its target's answered generation reaches its own, so a page that
// reads only the newest report still settles, and the page keeps no
// deadline of its own. A leave has its own id, apart from every row's, so a
// leave's act never settles or busies a row.
import { projectedError } from "../../../../lib/error_codes.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import type { MembershipFailure as Failure, MembershipReport } from "./model.ts";

/** One supervision report, as every page reads it from the session. */
export type MembershipState = MembershipReport;

interface Waiter {
	/** The act's generation, or infinity until the session answers the ask. */
	generation: number;
	/** The failure a report that answers this act holds for it. */
	held(): Error | null;
	resolve(): void;
	reject(error: unknown): void;
}

/** The acts on one kind of target, rows or leaves, and what the latest
 * report answered for each. */
class Ledger {
	answered = new Map<string, number>();
	retrying: ReadonlySet<string> = new Set();
	/** Per target, the asks still on their way to the session. */
	readonly asking = new Map<string, number>();
	/** Per target, the latest generation this page asked for that no report
	 * has answered yet. */
	readonly requested = new Map<string, number>();
	readonly waiting = new Map<string, Waiter[]>();
	busy(id: string): boolean {
		return this.retrying.has(id) || this.asking.has(id) || this.requested.has(id);
	}
	busyIds(): ReadonlySet<string> {
		return new Set([...this.retrying, ...this.asking.keys(), ...this.requested.keys()]);
	}
	asked(id: string): void {
		const asking = (this.asking.get(id) ?? 0) - 1;
		if (asking > 0) this.asking.set(id, asking);
		else this.asking.delete(id);
	}
	forget(id: string, waiter: Waiter | null): void {
		const others = (this.waiting.get(id) ?? []).filter((held) => held !== waiter);
		if (others.length === 0) this.waiting.delete(id);
		else this.waiting.set(id, others);
	}
	/** Give `waiter` its generation, and settle it now when a report already
	 * answered it before the ask did. */
	take(id: string, waiter: Waiter, generation: number): void {
		if (generation > (this.answered.get(id) ?? 0)) {
			this.requested.set(id, Math.max(generation, this.requested.get(id) ?? 0));
		}
		waiter.generation = generation;
		if ((this.answered.get(id) ?? 0) < generation) return;
		if (!(this.waiting.get(id) ?? []).includes(waiter)) return;
		this.settleEach(id, [waiter]);
	}
	/** Take a report's answers, settling each act they answer. */
	reported(answered: Record<string, number>, retrying: readonly string[]): void {
		this.answered = new Map(Object.entries(answered));
		this.retrying = new Set(retrying);
		for (const [id, requested] of [...this.requested]) {
			if ((this.answered.get(id) ?? 0) >= requested) this.requested.delete(id);
		}
		for (const [id, waiters] of [...this.waiting]) {
			const answered = this.answered.get(id) ?? 0;
			this.settleEach(id, waiters.filter((waiter) => waiter.generation <= answered));
		}
	}
	/** End every waiting act with `settle`, because no report will answer
	 * them. */
	end(settle: (waiter: Waiter) => void): void {
		const waiting = [...this.waiting.values()].flat();
		this.waiting.clear();
		this.requested.clear();
		this.retrying = new Set();
		for (const waiter of waiting) settle(waiter);
	}
	settleEach(id: string, ended: readonly Waiter[]): void {
		if (ended.length === 0) return;
		const waiting = (this.waiting.get(id) ?? []).filter((waiter) => !ended.includes(waiter));
		if (waiting.length === 0) this.waiting.delete(id);
		else this.waiting.set(id, waiting);
		for (const waiter of ended) {
			const error = waiter.held();
			if (error == null) waiter.resolve();
			else waiter.reject(error);
		}
	}
}

export class MembershipAnswers {
	#stopped = false;
	#failures = new Map<string, Failure>();
	#leaves = new Map<string, Failure>();
	readonly #rows = new Ledger();
	readonly #leaving = new Ledger();
	readonly #listeners = new Set<() => void>();
	/** The failure the latest report holds for row `id`'s membership, as the
	 * error a press explains, or null when it holds none. */
	failure(id: string): Error | null {
		const failure = this.#failures.get(id);
		return failure == null ? null : projectedError(failure.failure, failure.reason);
	}
	/** The failure the latest report holds for leave `id`, or null when it
	 * holds none. */
	leaveFailure(id: string): Error | null {
		const failure = this.#leaves.get(id);
		return failure == null ? null : projectedError(failure.failure, failure.reason);
	}
	/** Whether row `id` waits on an act: one this page asked for that the
	 * session has not answered, or one the latest report shows under way,
	 * whichever page asked for it. */
	busy(id: string): boolean {
		return this.#rows.busy(id);
	}
	/** Every row `busy` holds. */
	busyRows(): ReadonlySet<string> {
		return this.#rows.busyIds();
	}
	/** Whether leave `id` waits on an act, as `busy` says for a row. */
	leaveBusy(id: string): boolean {
		return this.#leaving.busy(id);
	}
	/** Every leave `leaveBusy` holds. */
	busyLeaves(): ReadonlySet<string> {
		return this.#leaving.busyIds();
	}
	/** Ask for an act on row `id` with `ask`, which answers its generation,
	 * and settle once a report answers that generation: with nothing when the
	 * report holds no failure for the row, or rejecting with the failure it
	 * holds. The row is busy from the ask on. Aborting `signal` ends the wait
	 * with nothing, because the person's page went away: the session's act
	 * goes on, the row stays busy until it is answered, and its report still
	 * shows. */
	act(id: string, ask: () => Promise<number>, signal?: AbortSignal): Promise<void> {
		return this.#await(this.#rows, id, () => this.failure(id), ask, signal);
	}
	/** Ask for an act on leave `id`, settling as `act` does with the leave's
	 * own outcome. */
	actOnLeave(id: string, ask: () => Promise<number>, signal?: AbortSignal): Promise<void> {
		return this.#await(this.#leaving, id, () => this.leaveFailure(id), ask, signal);
	}
	async #await(
		ledger: Ledger,
		id: string,
		held: Waiter["held"],
		ask: () => Promise<number>,
		signal?: AbortSignal,
	): Promise<void> {
		if (this.#stopped) throw new LocalRefusal("session-closed");
		if (signal?.aborted) return;
		let waiter: Waiter | null = null;
		const answered = new Promise<void>((resolve, reject) => {
			waiter = { generation: Infinity, held, resolve, reject };
			ledger.waiting.set(id, [...ledger.waiting.get(id) ?? [], waiter]);
		});
		const stopped = () => {
			ledger.forget(id, waiter);
			waiter?.resolve();
		};
		signal?.addEventListener("abort", stopped, { once: true });
		ledger.asking.set(id, (ledger.asking.get(id) ?? 0) + 1);
		this.#changed();
		try {
			let generation: number;
			try {
				generation = await ask();
			} catch (error) {
				ledger.asked(id);
				throw error;
			}
			// The act is requested before its ask stops counting, so the target
			// never reads as idle between the two.
			if (waiter != null) ledger.take(id, waiter, generation);
			ledger.asked(id);
			this.#changed();
			return await answered;
		} catch (error) {
			// A refused ask was never taken, so no report will answer it.
			ledger.forget(id, waiter);
			this.#changed();
			throw error;
		} finally {
			signal?.removeEventListener("abort", stopped);
		}
	}
	/** Call `listener` after each report is taken and each time a row's or a
	 * leave's busy state may change. Answers the unsubscribe. */
	subscribe(listener: () => void): () => void {
		this.#listeners.add(listener);
		return () => this.#listeners.delete(listener);
	}
	/** Take one report. A failed supervision settles every waiting act with
	 * its failure, because no report will answer them. */
	reported(state: MembershipState): void {
		if (state.sourceFailure != null) {
			const error = projectedError(state.failure, state.sourceFailure);
			for (const ledger of [this.#rows, this.#leaving]) ledger.end((waiter) => waiter.reject(error));
		} else {
			const failures = state.failures ?? [];
			const leaves = (failure: Failure) => failure.target.kind === "leave";
			this.#failures = new Map(
				failures.filter((failure) => !leaves(failure)).map((failure) => [failure.target.id, failure]),
			);
			this.#leaves = new Map(failures.filter(leaves).map((failure) => [failure.target.id, failure]));
			this.#rows.reported(state.answered ?? {}, state.retrying ?? []);
			this.#leaving.reported(state.leavesAnswered ?? {}, state.leavesRetrying ?? []);
		}
		this.#changed();
	}
	/** Refuse every waiting act and each one after it, because a closed
	 * session reports nothing more. */
	stop(): void {
		this.#stopped = true;
		const closed = new LocalRefusal("session-closed");
		for (const ledger of [this.#rows, this.#leaving]) ledger.end((waiter) => waiter.reject(closed));
		this.#changed();
	}
	#changed(): void {
		for (const listener of this.#listeners) listener();
	}
}
