// The change each submitted draft holds in the session until its outcome is
// known. Recovery belongs to that draft: a new one in the same conversation is
// a separate gesture, and cannot become a retry of an old receipt. The
// session's bounded completion registry keeps the uncertain ones.
import type { Draft } from "../../../store/projection.ts";
import type { Committed } from "./committed.ts";
import type { ManagedOperation } from "./operation.ts";
import type { ManagedRoomsSession } from "../session.ts";

export function retainedChanges(session: ManagedRoomsSession) {
	const retained = new WeakMap<Draft, string>();
	/** Complete the change `draft` retains as `id`. The draft lets the id go
	 * once the session holds it no longer, however the completion ended, so a
	 * receipt that left the session is never asked after again. */
	async function completeRetained(draft: Draft, id: string): Promise<void> {
		try {
			await session.completeOperation(id);
		} finally {
			if (!session.pending.includes(id)) retained.delete(draft);
		}
	}
	async function gesture(
		draft: Draft,
		prepare: (id: string) => Promise<ManagedOperation>,
		complete: (command: ManagedOperation, after: Committed) => Promise<void>,
		retain?: (id: string) => void,
	): Promise<void> {
		const previous = retained.get(draft);
		if (previous != null) return await completeRetained(draft, previous);
		const id = crypto.randomUUID();
		retained.set(draft, id);
		try {
			retain?.(id);
			await session.execute(id, () => prepare(id), async (command, after) => {
				await complete(command, after);
				retained.delete(draft);
			});
		} catch (error) {
			if (!session.pending.includes(id)) retained.delete(draft);
			throw error;
		}
	}
	return { retained, completeRetained, gesture };
}
