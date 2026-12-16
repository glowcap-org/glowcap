// A person's acts on a row's membership and on a failed leave: a row's
// retry and change, and a leave's retry and dismissal. Each asks the session,
// which answers with the act's generation, and settles once a report answers
// that generation (`MembershipAnswers`).
import type { ManagedActions } from "./actions.ts";
import type { MembershipAnswers } from "./membership_answers.ts";

/** The session verbs an act sends through. */
type ActPort = Pick<ManagedActions, "retryMembership" | "membershipChanged" | "retryLeave" | "dismissLeave">;

export class MembershipActs {
	readonly #answers: MembershipAnswers;
	readonly #actions: () => ActPort;
	/** `actions` answers the port the session holds when an act is sent. */
	constructor(answers: MembershipAnswers, actions: () => ActPort) {
		this.#answers = answers;
		this.#actions = actions;
	}
	/** Ask the session to retry the membership of row `id` after it failed,
	 * and settle on the report that answers it: with nothing once it holds no
	 * failure for the row, or rejecting with the failure it holds. `write`,
	 * when given, commits what the retry runs under first, and the row is
	 * busy from the press on. */
	retry(id: string, signal?: AbortSignal, write?: () => Promise<void>): Promise<void> {
		const retry = () => this.#actions().retryMembership(id);
		return this.#answers.act(id, write == null ? retry : () => write().then(retry), signal);
	}
	/** Change row `id` with `write`, then settle once the session answers the
	 * change with the row's membership settled, as a retry settles. */
	change(id: string, write: () => Promise<void>, signal?: AbortSignal): Promise<void> {
		return this.#answers.act(id, () => write().then(() => this.#actions().membershipChanged(id)), signal);
	}
	/** Retry failed leave `id`, settling as a retry does with the leave's own
	 * outcome. */
	retryLeave(id: string): Promise<void> {
		return this.#answers.actOnLeave(id, () => this.#actions().retryLeave(id));
	}
	/** Give up failed leave `id`, settling once a report answers the
	 * dismissal. */
	dismissLeave(id: string): Promise<void> {
		return this.#answers.actOnLeave(id, () => this.#actions().dismissLeave(id));
	}
}
