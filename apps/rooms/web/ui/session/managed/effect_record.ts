// What the page keeps of one change, by its id, and whether that is a change
// the person decides.
import type { ManagedOperation } from "./operation.ts";
import type { OperationLifecycle } from "./lifecycle.ts";
import type { CancellationRecovery } from "./cancellation.ts";

export interface EffectRecord {
	lifecycle: OperationLifecycle;
	operation?: ManagedOperation;
	/** The receipt the page finished while its completion still has work to
	 * run: the completion runs again over it, and the session is not asked for it. */
	finished?: ManagedOperation;
	preparing?: boolean;
	recovering?: Promise<ManagedOperation>;
	completing?: Promise<boolean>;
	result?: Promise<unknown>;
	intent?: { name: string; args: string[]; scope: string | null };
	command?: Promise<ManagedOperation>;
	completion?: (operation: ManagedOperation) => Promise<unknown>;
	adopted?: boolean;
	signal?: AbortSignal;
	cancellation?: CancellationRecovery;
}

/** Whether the page holds a change under `record`: a receipt, one it
 * finished, or a result it adopted. Each is listed for the person to decide. */
export function holds(record: EffectRecord): boolean {
	return record.operation != null || record.finished != null || record.adopted === true;
}

/** The receipt `record` holds, or the one the page finished. */
export function heldReceipt(record: EffectRecord | undefined): ManagedOperation | undefined {
	return record?.operation ?? record?.finished;
}
