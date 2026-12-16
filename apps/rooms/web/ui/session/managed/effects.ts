// Own retained gestures from preparation through result acquisition, and the
// receipts the page restores, resumes, or moves onto a new link.
import { invariant } from "../../../../lib/invariant.ts";
import { connectionLost, LocalRefusal } from "../../../../lib/text/failure.ts";
import { conversationById } from "./conversation_lookup.ts";
import type { RoomsManagedCommand, RoomsManagedWorkspace } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { ManagedRoomsSession } from "./session.ts";
import type { WorkspaceSnapshot } from "./model.ts";
import { ManagedOperation, ResultExpired, WorkspaceConflict } from "./operation.ts";
import { releaseEffect } from "./recovery.ts";
import { resumeReceipt, type ResumeRecords } from "./effects_resume.ts";
import { sentWords } from "./sent_words.ts";
import type { ReleaseEnd, ReleaseWait } from "./release.ts";
import { admitCommand } from "./admission.ts";
import {
	ChangeEndings,
	type Ended,
	endedWith,
	type EndListener,
	receiptSeen,
	type ReceiptVerdict,
	rehome,
	surviving,
	verdictOf,
} from "./effects_link.ts";
import { type LinkHandle, type LinkPort, liveWorkspace } from "./link_port.ts";
import { watchReceipt } from "./effects_watch.ts";
import { SubmissionRefused, submitCommand } from "./acquisition.ts";
import { completeResult } from "./completion.ts";
import { Committed } from "./committed.ts";
import { SESSION_CONTENT } from "../../../../lib/session_content_data.ts";
import { managedSessionText as managedText } from "../../../../lib/text/managed_session.ts";

import { gesturesConflict, reservedScope } from "./gestures.ts";
import { pendingStanding, roomStandingPending, standingVersion } from "./pending_standing.ts";
import { HeldRecords } from "./held_records.ts";
import { LineCopies } from "./line_copies.ts";
import { OperationLifecycle } from "./lifecycle.ts";
import { CancellationRecovery } from "./cancellation.ts";
import { type EffectRecord, heldReceipt, holds } from "./effect_record.ts";
import { TrackedJobs } from "./tracked_jobs.ts";
import { ListedReceipts } from "./listed_receipts.ts";

/** Prepare a change over `workspace()`, the handle of the link its turn runs
 * over. A preparation reads that handle and no other, so its receipt belongs
 * to the link that prepared it. It reads the handle after its last await, and
 * a link replaced before then throws a loss, so the change is prepared again
 * over the new link. */
export type Preparation = (workspace: () => RoomsManagedWorkspace) => Promise<RoomsManagedCommand>;

interface Environment extends LinkPort, ReleaseWait {
	stopped(): boolean;
	observationFailure(): unknown;
	change(): number;
	changed(): void;
	wait(change: number, signal?: AbortSignal): Promise<void>;
	report(source: string, error: unknown): void;
}

export class ManagedEffects {
	readonly #records = new HeldRecords();
	#commandTail: Promise<void> = Promise.resolve();
	readonly #inFlight = new TrackedJobs();
	readonly #endings = new ChangeEndings((error) => this.environment.report(managedText.resultRecovery, error));
	/** The receipts this page listed from the session's inventory, and the
	 * sends among them the session never sent. */
	readonly listed: ListedReceipts = new ListedReceipts({
		link: () => this.environment,
		adopts: () => this.session.permits("resolvePending"),
		held: (id) => this.#records.has(id),
		undecided: (id) => this.#records.waits(id) && !this.#releasing.has(id),
		elsewhere: (id) => this.#elsewhere(id),
		retain: (operation) => {
			this.#record(operation.id).operation = operation;
		},
		orphan: (operation) => this.#records.get(operation.id)?.lifecycle.orphan(),
		finish: (operation) => this.finish(operation),
		complete: (operation) => this.completeResult(operation),
		report: (error) => this.environment.report(managedText.resultRecovery, error),
		changed: () => this.environment.changed(),
	});
	/** What each send the session never sent, held by no record here, asked. */
	readonly unsent = this.listed.unsent;
	/** The changes this page is letting go now. */
	readonly #releasing = new Set<string>();
	/** The room's lines, which say whether a change went through. */
	readonly copies = new LineCopies();
	#record(id: string): EffectRecord {
		let record = this.#records.get(id);
		if (record == null) {
			if (this.#records.size >= SESSION_CONTENT.limits.effects) {
				throw new LocalRefusal("unfinished-limit");
			}
			record = { lifecycle: new OperationLifecycle(id, () => this.environment.changed()) };
			this.#records.set(id, record);
		}
		return record;
	}
	/** What resuming a receipt reaches of the records here. */
	readonly #resuming: ResumeRecords = {
		record: (id) => this.#record(id),
		holds: (id, record) => this.#records.get(id) === record,
		forget: (record) => this.#records.forget(record),
		settle: (operation) => this.#settle(operation),
	};
	constructor(readonly session: ManagedRoomsSession, readonly environment: Environment) {}
	/** The receipt this page holds for `id`, if any. */
	heldOperation(id: string): ManagedOperation | undefined {
		return this.#records.get(id)?.operation;
	}
	readNow(): Promise<WorkspaceSnapshot> {
		return this.session.readNow();
	}
	get standingVersion(): string {
		return standingVersion(this.#records.intents);
	}
	standing(name: string, target: string | null, accepted: string | null): string | null {
		return pendingStanding(this.#records.intents, name, target, accepted);
	}
	roomStandingPending(target: string): boolean {
		return roomStandingPending(this.#records.intents, target);
	}
	get diagnostics() {
		return this.#records.diagnostics;
	}
	get resources() {
		return { effects: this.#records.size, workers: this.#inFlight.size };
	}
	get pendingOperations(): Iterable<ManagedOperation> {
		return this.#records.pendingOperations;
	}
	get preparing(): boolean {
		return this.#records.preparing;
	}
	get pending(): readonly string[] {
		return this.#records.pending;
	}
	get recoverable(): readonly string[] {
		return this.#records.recoverable;
	}
	get cancelledConversations(): readonly string[] {
		return this.#records.cancelledConversations;
	}
	/** Adopt the receipts the session holds that this page has no record of
	 * (`ListedReceipts.restore`). */
	restore(): Promise<void> {
		return this.listed.restore();
	}
	resumeRestore(): Promise<void> {
		return this.listed.resumeRestore();
	}
	/** End `id`, a listed change another window released or ended. This page
	 * cannot tell how it ended, so it gives no words back and says where it was
	 * handled. */
	#elsewhere(id: string): void {
		const record = this.#records.get(id);
		const held = record?.operation;
		this.end(id, { verdict: "elsewhere" });
		if (held != null) this.finish(held);
		if (record != null) this.#records.forget(record);
		this.environment.changed();
	}
	command(
		name: string,
		args: string[] = [],
		operation: string = crypto.randomUUID(),
		validate?: (snapshot: WorkspaceSnapshot) => void,
		signal?: AbortSignal,
	): Promise<ManagedOperation> {
		const own = this.#records.get(operation);
		try {
			if (own?.command != null) {
				invariant(
					own.intent?.name === name && JSON.stringify(own.intent.args) === JSON.stringify(args),
					"the submitted gesture has different contents",
				);
				return own.command;
			}
			this.reserve(operation, name, args);
		} catch (error) {
			return Promise.reject(error);
		}
		const record = this.#records.get(operation);
		invariant(record != null, "a reserved gesture has its record");
		const task = record.command = admitCommand(this.session, name, args, operation, validate, signal).finally(
			() => {
				record.command = undefined;
				if (record.operation == null && record.completion == null) this.#records.forget(record);
				this.environment.changed();
			},
		);
		this.environment.changed();
		return task;
	}
	/** Reserve conflict ownership before non-command preparation, such as reading
	 * picked files. It follows the same command policy until the receipt retires. */
	reserve(operation: string, name: string, args: string[]): void {
		const scope = reservedScope(this.session.current, name, args);
		for (const [id, record] of this.#records) {
			if (
				id !== operation && record.intent != null && gesturesConflict(
					record.intent,
					{ name, args, scope },
					(id) => conversationById(this.session.current, id)?.directory,
				)
			) {
				throw new LocalRefusal("change-blocked");
			}
		}
		const record = this.#record(operation);
		record.intent = { name, args: [...args], scope };
	}

	// A gesture registers its completion before preparation. Lost admission or
	// acquisition acknowledgments retain that exact gesture; recovery completes
	// its original result rather than preparing another upstream operation.
	async execute<T>(
		operation: string,
		prepare: () => Promise<ManagedOperation>,
		then: (operation: ManagedOperation, after: Committed) => Promise<T>,
		signal?: AbortSignal,
	): Promise<T> {
		const after = new Committed(this.session, (source, error) => this.environment.report(source, error));
		const complete = (held: ManagedOperation) => then(held, after);
		let value: T | undefined;
		if (this.#records.get(operation)?.completion != null) {
			throw new LocalRefusal("change-owned");
		}
		const record = this.#record(operation);
		record.completion = complete;
		record.signal = signal;
		record.cancellation = new CancellationRecovery(
			signal,
			() =>
				!this.environment.stopped() && record.completing == null && this.#records.get(operation) === record &&
				holds(record),
			() => this.completeOperation(operation),
			() => this.environment.changed(),
		);
		const task = this.#inFlight.track(record.lifecycle.own("preparing", async () => {
			value = await surviving(this, operation, await prepare(), complete) as T;
			record.adopted = true;
			return true;
		}));
		record.completing = task;
		try {
			await task;
			record.completion = undefined;
			if (record.operation == null) this.#records.forget(record);
			return value as T;
		} catch (error) {
			if (!holds(record)) this.#records.forget(record);
			record.completing = undefined;
			const recovery = record.cancellation?.idle();
			if (recovery != null) {
				await recovery;
				signal?.throwIfAborted();
			}
			// A completion that finished its receipt and then failed has nobody left
			// to run it again once no cancellation recovers it. Its record would hold
			// the gesture's conversation against every later change.
			if (record.finished != null && record.operation == null) this.#records.forget(record);
			throw error;
		} finally {
			record.completing = undefined;
			this.environment.changed();
		}
	}
	/** Give up on a retained operation for good, say how the session
	 * answered, and end whatever shows it (`verdictFor`). See
	 * `releaseEffect`. */
	releaseOperation(id: string): Promise<ReleaseEnd> {
		const record = this.#records.get(id);
		if (record?.adopted) {
			return Promise.reject(new LocalRefusal("result-held"));
		}
		if (record?.operation?.acquiring) {
			return Promise.reject(new LocalRefusal("result-saving"));
		}
		if (record != null && !record.lifecycle.needsDecision) {
			return Promise.reject(new LocalRefusal("change-busy"));
		}
		const held = record?.operation;
		const receipt = heldReceipt(record);
		this.#releasing.add(id);
		return this.#inFlight.track(
			releaseEffect(this.environment, id).then((released) => {
				// Unless a later change took the id meanwhile.
				const taken = this.#records.get(id);
				const current = taken == null || taken === record;
				// A receipt the session kept went through.
				const verdict = this.verdictFor(
					id,
					released.answer === "kept" ? "committed" : released.status,
					receipt,
				);
				// A listed receipt the session no longer holds was let go or
				// ended in another window.
				const elsewhere = released.status == null && this.listed.has(id) && verdict !== "result-expired";
				// Whoever waits on the change hears how it ended before it leaves
				// the session, so a wait that ends with the change hears it first.
				if (current) this.end(id, elsewhere ? { verdict: "elsewhere" } : endedWith(verdict, released.words));
				if (held != null) this.finish(held);
				if (record != null) this.#records.forget(record);
				this.environment.changed();
				return released.answer;
			}).finally(() => this.#releasing.delete(id)),
		);
	}
	completeOperation(id: string): Promise<boolean> {
		const record = this.#record(id);
		const existing = record.completing;
		if (existing != null) return existing;
		const result = record.result;
		if (result != null) return result.then(() => true);
		const task = this.#inFlight.track(
			record.lifecycle.own("completing", async () => {
				if (record.adopted) {
					this.#records.forget(record);
					return true;
				}
				const held: { operation: ManagedOperation | null } = { operation: null };
				let expired = false;
				try {
					// A receipt the page finished is kept, as `surviving` keeps it across a
					// loss: a completion that failed after its result was acquired runs
					// again over it, and the receipt is not looked up as lost.
					const kept = record.operation ?? record.finished;
					const finished = kept?.finished ? kept : null;
					await surviving(this, id, finished, async (operation) => {
						held.operation = operation;
						const complete = record.completion;
						if (complete == null) await this.completeResult(operation);
						else await complete(operation);
					});
					record.adopted = true;
					record.finished = undefined;
				} catch (error) {
					if (!(error instanceof ResultExpired)) throw error;
					// Committed, with nothing left to acquire: settle and journal the loss.
					// A receipt the session no longer holds was already ended there.
					expired = this.#records.get(id) === record;
					if (held.operation != null && record.operation === held.operation) this.finish(held.operation);
					this.environment.report(managedText.resultRecovery, error);
				}
				if (record.operation == null) {
					this.#records.forget(record);
					if (expired) this.end(id, { verdict: "result-expired" });
				}
				return true;
			}).finally(() => {
				record.completing = undefined;
				this.environment.changed();
			}),
		);
		record.completing = task;
		return task;
	}
	completeResult(operation: ManagedOperation): Promise<unknown> {
		const record = this.#record(operation.id);
		const existing = record.result;
		if (existing != null) return existing;
		const task = this.#inFlight.track(
			record.lifecycle.own("acquiring", () => completeResult(this.session, operation)).then((result) => {
				this.finish(operation);
				return result;
			}).finally(() => {
				record.result = undefined;
				this.environment.changed();
			}),
		);
		record.result = task;
		return task;
	}
	perform(operation: string, prepare: Preparation): Promise<ManagedOperation> {
		const record = this.#record(operation);
		return this.#inFlight.track(record.lifecycle.own("queued", () => this.#perform(operation, prepare))).finally(
			() => {
				if (record.operation == null && record.completion == null && record.intent == null) {
					this.#records.forget(record);
				}
			},
		);
	}
	async #perform(operation: string, prepare: Preparation): Promise<ManagedOperation> {
		if (this.environment.stopped()) throw new LocalRefusal("session-closed");
		const record = this.#record(operation);
		if (record.operation != null || record.preparing) {
			throw new LocalRefusal("change-replay-required");
		}
		// One first send over a live link. A connection lost on the way was charged
		// to the link the send ran on and is the caller's to read. Any other
		// failure stands.
		const attempt = async (): Promise<{ admitted: ManagedOperation | null; lost: unknown }> => {
			record.preparing = true;
			try {
				await this.environment.ready("not-sent");
				return { admitted: await this.#turn(operation, prepare), lost: null };
			} catch (error) {
				if (!connectionLost(error)) throw error;
				return { admitted: null, lost: error };
			} finally {
				record.preparing = false;
				this.environment.changed();
			}
		};
		// A connection lost before the change was submitted sent nothing, so it
		// is prepared again as a first send, which waits for a live link as any
		// first send does. Only an attached page meets that loss here. Each
		// attempt waits at most the link's wait for a live link and then ends the
		// press with the link's refusal, but no count bounds the attempts: each
		// needs a link that came back after the last loss, so only a link that
		// keeps coming back and dropping before the submit keeps the press
		// working, and the link's notice says why. Of the calls a change prepares, Rust
		// names only an attached one unreachable with no status, and
		// `liveWorkspace` names a replaced link, which a session this browser
		// runs never has. One lost while or after it was submitted is looked up
		// by its id over the next link: the session's record settles it, and
		// with none the page never sends it again.
		let sent = await attempt();
		while (sent.admitted == null) {
			const submitted = this.heldOperation(operation);
			if (submitted == null) {
				sent = await attempt();
				continue;
			}
			if (!await this.environment.relinkedAfter(sent.lost)) throw sent.lost;
			return await this.#settle(await rehome(this, submitted));
		}
		return await this.#settle(sent.admitted);
	}
	/** This viewer's writes share one revision authority, so admissions take
	 * turns that end at admission. Each receipt then settles on its own, and a
	 * slow upstream effect holds back no later gesture. */
	async #turn(operation: string, prepare: Preparation): Promise<ManagedOperation> {
		const previous = this.#commandTail;
		const { promise: turn, resolve: release } = Promise.withResolvers<void>();
		this.#commandTail = turn;
		try {
			await previous;
			if (this.environment.stopped()) throw new LocalRefusal("session-closed");
			return await this.environment.over((link) => this.#admit(operation, link, prepare));
		} finally {
			release();
		}
	}
	/** Prepare and submit `operation` over `link`, the link current when its
	 * turn came. */
	async #admit(
		operation: string,
		link: LinkHandle,
		prepare: Preparation,
	): Promise<ManagedOperation> {
		const request = await prepare(liveWorkspace(this.environment, link));
		if (this.environment.stopped()) {
			request.free();
			throw new LocalRefusal("session-closed");
		}
		const record = this.#record(operation);
		const pending = new ManagedOperation(
			operation,
			request,
			link,
			undefined,
			(error) => record.lifecycle.orphan(error),
		);
		record.operation = pending;
		record.lifecycle.phase = "admitting";
		record.lifecycle.outcome = "unknown";
		this.environment.changed();
		// A conflict or a refusal admitted nothing: no receipt holds this command,
		// so it is freed here and leaves nothing to decide. Only a submission
		// nothing settled throws through with the operation kept.
		const admitted = await submitCommand(request);
		if (admitted.status === "conflict" || admitted.status === "refused") {
			record.operation = undefined;
			record.lifecycle.outcome = "notAdmitted";
			request.free();
			this.environment.changed();
			if (admitted.status === "refused") {
				throw new SubmissionRefused(admitted.reason ?? managedText.acquisitionRefused, admitted.failure);
			}
			await this.readNow();
			throw new WorkspaceConflict();
		}
		pending.observeStatus(admitted.status);
		record.lifecycle.phase = "settling";
		return pending;
	}
	/** Watch a receipt until it settles. When its link breaks, the page waits for
	 * the next one and resumes the receipt over it, so the change settles once
	 * with what the session recorded. */
	async #settle(operation: ManagedOperation): Promise<ManagedOperation> {
		try {
			return await this.environment.overStamped(
				operation.stamp,
				() => watchReceipt(this, this.#record(operation.id).lifecycle, operation),
			);
		} catch (error) {
			if (!await this.environment.relinkedAfter(error)) throw error;
			return await resumeReceipt(this, this.#resuming, operation.id);
		}
	}
	finish(operation: ManagedOperation): void {
		const record = this.#records.get(operation.id);
		if (record?.operation !== operation) {
			invariant(false, "this operation belongs to another viewer");
		}
		operation.finish();
		record.operation = undefined;
		if (record.completion == null) this.#records.forget(record);
		else record.finished = operation;
		this.environment.changed();
	}
	/** Finish `operation`, whose receipt the session reads as `status`, or holds
	 * no longer (null), forget its record with any completion it keeps, and end
	 * whatever shows it. Nothing under its id is left to complete or decide, so
	 * a later change may take the id. A send that never went out ends with its
	 * words, and with the session's `reason` when it gave one. Returns the
	 * verdict. */
	finishEnded(operation: ManagedOperation, status: "unsent" | null, reason?: Error): ReceiptVerdict {
		const record = this.#records.get(operation.id);
		const verdict = this.verdictFor(operation.id, status, heldReceipt(record) ?? operation);
		const words = verdict === "result-expired" ? undefined : sentWords(operation.request);
		this.finish(operation);
		if (record != null) this.#records.forget(record);
		this.end(operation.id, endedWith(verdict, words, reason));
		return verdict;
	}
	/** A line carrying the change `id` arrived, so whoever reads how it would
	 * end reads again while the page holds it. */
	copyArrived(id: string): void {
		if (this.#records.has(id) || this.unsent.has(id)) this.environment.changed();
	}
	/** How letting the change `id` go would end it, while the session reads its
	 * receipt as `status`, or holds none (null). */
	ending(id: string, status: string | null): ReceiptVerdict {
		return this.verdictFor(id, status, heldReceipt(this.#records.get(id)));
	}
	/** The verdict on the change `id`, whose receipt the session reads as
	 * `status`, or holds no longer (null), from what the page saw of it: its
	 * held receipt (`receipt`) and the room's copy of its line. */
	verdictFor(
		id: string,
		status: string | null,
		receipt: Pick<ManagedOperation, "committed"> | undefined,
	): ReceiptVerdict {
		return verdictOf(receiptSeen(status, this.copies.seen(id, receipt)));
	}
	/** Hear each change the page let go without its outcome, under its id and
	 * verdict, before its gesture hears the verdict. */
	onEnded(listener: EndListener): () => void {
		return this.#endings.listen(listener);
	}
	/** End whatever shows the change `id`, which the page let go as `ended`.
	 * Held acquisitions end here too, so every change the page lets go ends the
	 * same way. */
	end(id: string, ended: Ended): void {
		this.listed.forget(id);
		this.#endings.end(id, ended);
	}
	resume(operation: string): Promise<ManagedOperation> {
		if (this.environment.stopped()) return Promise.reject(new LocalRefusal("session-closed"));
		const record = this.#record(operation);
		if (record.recovering != null) return record.recovering;
		if (record.preparing) return Promise.reject(new LocalRefusal("still-working"));
		const task = this.#inFlight.track(
			record.lifecycle.own("settling", () => resumeReceipt(this, this.#resuming, operation)).finally(() => {
				record.recovering = undefined;
				if (record.operation == null && record.completion == null) this.#records.forget(record);
				this.environment.changed();
			}),
		);
		record.recovering = task;
		return task;
	}
	async close(): Promise<void> {
		await this.#inFlight.settled();
		await Promise.all([...this.pendingOperations].map((operation) => operation.close()));
		for (const record of this.#records.values()) record.cancellation?.dispose();
		this.#records.clear();
	}
}
