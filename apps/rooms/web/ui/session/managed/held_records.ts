// The records the page keeps of its changes, by id, and what they say
// together: which the session holds, which wait on the person, and what each
// intends.
import type { ManagedOperation } from "./operation.ts";
import { type EffectRecord, holds } from "./effect_record.ts";
import type { HeldIntents, StandingIntent } from "./pending_standing.ts";

export class HeldRecords extends Map<string, EffectRecord> {
	/** What each change intends, by id. */
	get intents(): HeldIntents {
		return [...this].map(([id, record]): [string, StandingIntent | undefined] => [id, record.intent]);
	}
	get diagnostics() {
		return [...this.values()].map((record) => record.lifecycle.inspect());
	}
	get pendingOperations(): Iterable<ManagedOperation> {
		return [...this.values()].flatMap((record) => record.operation == null ? [] : [record.operation]);
	}
	/** Whether a change is being prepared and not yet submitted, so the
	 * session holds no record of it. */
	get preparing(): boolean {
		return [...this.values()].some((record) => record.preparing === true);
	}
	get pending(): readonly string[] {
		return [...this].filter(([, record]) => holds(record)).map(([id]) => id);
	}
	get recoverable(): readonly string[] {
		return [...this.keys()].filter((id) => this.waits(id));
	}
	/** Whether the change `id` waits on the person, with no work running on it. */
	waits(id: string): boolean {
		const record = this.get(id);
		return record != null && holds(record) && record.lifecycle.needsDecision && !record.cancellation?.pending;
	}
	/** Forget `record` if its id still names it. A record forgotten while its
	 * work ran leaves the id to whichever change took it since. */
	forget(record: EffectRecord): void {
		const { id } = record.lifecycle;
		if (this.get(id) !== record) return;
		record.cancellation?.dispose();
		this.delete(id);
	}
	get cancelledConversations(): readonly string[] {
		// Creation names a new conversation with its operation ID. Direct
		// reconnection can reuse saved data and must not retire its presentation.
		return [...this].filter(([, record]) => record.intent?.name === "openManagedRoom" && record.signal?.aborted)
			.map(([id]) => id);
	}
}
