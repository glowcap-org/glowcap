// Resuming a receipt the page holds or the session recorded: over the link it
// was made on, moved onto a new link, or recovered from the session by its id.
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import type { ManagedEffects } from "./effects.ts";
import { absent, rehome, verdictRefusal } from "./effects_link.ts";
import { type EffectRecord, heldReceipt } from "./effect_record.ts";
import { ManagedOperation } from "./operation.ts";
import { resumeEffect } from "./recovery.ts";

/** What resuming reaches inside `ManagedEffects`: the record it holds for an
 * id, made when absent (`record`), whether that record is still the one held
 * (`holds`), forgetting it (`forget`), and watching a receipt until it settles
 * (`settle`). */
export interface ResumeRecords {
	record(id: string): EffectRecord;
	holds(id: string, record: EffectRecord): boolean;
	forget(record: EffectRecord): void;
	settle(operation: ManagedOperation): Promise<ManagedOperation>;
}

/** Resume the change `operation` until its receipt settles. A receipt the
 * session no longer holds ends with its verdict, which this throws. */
export async function resumeReceipt(
	effects: ManagedEffects,
	records: ResumeRecords,
	operation: string,
): Promise<ManagedOperation> {
	const { environment } = effects;
	const record = records.record(operation);
	const request = record.operation;
	// An answered receipt has nothing left to look up, over this link or a new one.
	if (request?.answered) return await records.settle(request);
	if (request != null && !environment.isCurrent(request.stamp)) {
		return await records.settle(await rehome(effects, request));
	}
	if (request?.acquiring) {
		await environment.overStamped(request.stamp, () => request.retryAcquisition());
		await effects.session.committed.readOr<unknown>(null, (reads) => reads.readNow());
		return request;
	}
	if (request != null) {
		// The held request already owns its intent and source. Continuing a
		// known receipt uses ordinary completion; cold or unknown receipts
		// still pass through privileged recovery below.
		let status: string | null;
		try {
			status = await request.status();
		} catch {
			// Recovery checks exact absence before releasing an expired wrapper.
			status = null;
		}
		if (status === "committed" || status === "pending" || status === "unsent") return records.settle(request);
	}
	// The record travels the link it was recovered over, even if a newer one
	// replaces it while the lookup waits.
	const { recovered, link } = await environment.over(async (link) => ({
		recovered: await link.workspace.recoverEffect(operation),
		link,
	}));
	if (recovered == null) {
		// A retained wrapper has nothing left to recover, so `absent` releases
		// it rather than leave it to fail again, as a move to a new link does.
		if (request != null) return await absent(effects, request);
		// The record goes with any completion it keeps, so the id ends once.
		const verdict = effects.verdictFor(operation, null, heldReceipt(record));
		if (records.holds(operation, record)) {
			records.forget(record);
			effects.end(operation, { verdict });
		}
		throw verdictRefusal(verdict);
	}
	let retained = false;
	try {
		const status = await environment.overStamped(
			link,
			() =>
				resumeEffect(recovered, () => {
					if (request != null) effects.finish(request);
				}, (observed) => request?.observeStatus(observed)),
		);
		if (environment.stopped()) throw new LocalRefusal("session-closed");
		if (request != null) return await records.settle(request);
		if (status !== "committed") {
			throw new LocalRefusal("change-unconfirmed", {
				cause: `original receipt is ${status}`,
			});
		}
		const pending = new ManagedOperation(
			operation,
			recovered,
			link,
			status,
			(error) => record.lifecycle.orphan(error),
		);
		record.operation = pending;
		retained = true;
		environment.changed();
		return pending;
	} finally {
		if (!retained) recovered.free();
	}
}
