// One staged value and one retained write per draft: a conversation's own, and
// each room thread's, named by `draftKey` over the conversation's id.
// Projection never replaces a newer local edit with an older accepted snapshot.
import { conversationById } from "../conversation_lookup.ts";
import { draftConv, draftThread } from "../../../store/convs.ts";
import type { ManagedRoomsSession } from "../session.ts";
import { conversationIdentity, type ConversationIntent, type WorkspaceSnapshot } from "../model.ts";
import { LocalRefusal, refusalText } from "../../../../../lib/text/failure.ts";
import { WorkspaceConflict } from "../changes/operation.ts";

/** A changed destination or competing text, as opposed to an unrelated
 * workspace revision that a fresh admission can try again. */
class DraftConflict extends WorkspaceConflict {}

export interface DraftFailure {
	readonly text: string;
	readonly conflict: boolean;
	readonly linkCaused: boolean;
}

/** What a staged conversation's draft was, as this tab knows it. */
interface Origin {
	identity: string;
	/** The draft the session last confirmed holding. */
	accepted: string;
	/** The text of each write of this tab whose link was lost before the
	 * session confirmed it, so the session may hold any one of them. One entry
	 * per distinct text and lost link since `accepted` was last confirmed, and
	 * a confirmed write clears them. */
	readonly lost: Set<string>;
}

/** A rejoined room has a new seat but keeps its entrance. Only a draft for
 * that same entrance, publication, and initiating source can follow it.
 * Without an entrance, keep the fence on the exact live authority. */
function draftDestination(row: ConversationIntent): string {
	if (row.kind !== "room" || (row.access == null && row.accepted == null && row.publicEntry == null)) {
		return conversationIdentity(row);
	}
	return JSON.stringify([
		row.kind,
		row.id,
		row.directory,
		row.name,
		row.source,
		row.access,
		row.accepted,
		row.publicEntry?.access,
		row.publication,
	]);
}

/** The draft `row` keeps at `key`: its own, or one of its threads'. */
export function keptDraft(row: ConversationIntent, key: string): string {
	const thread = draftThread(key);
	if (thread == null) return row.draft;
	return row.kind === "room" ? row.threadDrafts?.find((kept) => kept.word === thread)?.draft ?? "" : "";
}

function rowOf(snapshot: WorkspaceSnapshot | null, key: string): ConversationIntent | undefined {
	return conversationById(snapshot, draftConv(key));
}

export class ManagedDrafts {
	readonly #session: ManagedRoomsSession;
	readonly #values = new Map<string, string>();
	// At most one scalar identity and accepted-text occurrence per staged
	// conversation, bounded by the admitted workspace shape. No snapshot or
	// capability wrapper survives here. Retirement releases the same row.
	readonly #origins = new Map<string, Origin>();
	readonly #jobs = new Map<string, Promise<void>>();
	/** This tab's draft write that is under way or that the session holds, by
	 * draft, and the text it carries. */
	readonly #writes = new Map<string, { operation: string; text: string }>();
	#stopped = false;
	/** Why each failed write failed, and whether the link caused it. */
	readonly #failures = new Map<string, DraftFailure>();
	failure(id: string): DraftFailure | undefined {
		return this.#failures.get(id);
	}
	sync(id: string): void {
		if (this.#failures.has(id)) return;
		this.#background(id);
	}
	/** The link to the session was replaced. Every edit whose write the link
	 * ended is written again. One the session refused waits for the person. */
	resume(): void {
		for (const [id, failure] of [...this.#failures]) if (failure.linkCaused) this.#background(id);
	}
	/** Let go of each conflict that is over, as when the other view sent or
	 * cleared the draft that competed. The edit here is written at its next
	 * change or send, so ending a conflict never makes an idle tab's words
	 * compete with the view in use. An edit the session already holds is done. */
	endConflicts(): void {
		const snapshot = this.#session.current;
		if (snapshot == null) return;
		for (const [id, failure] of [...this.#failures]) {
			const text = this.#values.get(id);
			const row = rowOf(snapshot, id);
			if (!failure.conflict || text == null || this.#jobs.has(id) || row == null) continue;
			if (!this.#writesOver(snapshot, id, text)) continue;
			if (keptDraft(row, id) === text) this.#drop(id);
			else this.#failures.delete(id);
		}
	}
	/** Whether a reload would drop an edit: one being written, or one the
	 * session does not provably hold. It holds an edit its snapshot shows, or
	 * one carried by a write it confirmed, which the reloaded page adopts. */
	get reloadLoses(): boolean {
		if (this.#jobs.size > 0) return true;
		for (const [id, text] of this.#values) if (!this.#held(id, text)) return true;
		return false;
	}
	/** Whether this tab holds words of the conversation `id`, or of one of its
	 * threads, that the session is not known to. */
	holdsAlone(id: string): boolean {
		return [...this.#values].some(([key, text]) =>
			draftConv(key) === id && text.trim() !== "" && !this.#held(key, text)
		);
	}
	#held(id: string, text: string): boolean {
		const row = rowOf(this.#session.current, id);
		if (row != null && keptDraft(row, id) === text) return true;
		const write = this.#writes.get(id);
		if (write?.text !== text) return false;
		for (const operation of this.#session.pendingOperations) {
			if (operation.id === write.operation) return operation.committed;
		}
		return false;
	}
	#background(id: string): void {
		void this.flush(id).catch(() => {
			// The persistent composer notice owns this failed background sync.
		});
	}
	constructor(session: ManagedRoomsSession) {
		this.#session = session;
	}
	value(id: string, accepted: string): string {
		return this.#values.get(id) ?? accepted;
	}
	/** The words of draft `id` now: those staged here, or those the session holds. */
	shown(id: string): string {
		const row = rowOf(this.#session.current, id);
		return this.value(id, row == null ? "" : keptDraft(row, id));
	}
	/** Acquiring a link for a joined public room replaces its public entrance
	 * in the workspace. The same live seat and public generation witness the
	 * transfer. A later rejoin can then follow the newly held entrance. */
	followRoomLinks(before: WorkspaceSnapshot | null, after: WorkspaceSnapshot): void {
		if (before == null) return;
		for (const [id, origin] of this.#origins) {
			const joined = rowOf(before, id);
			if (
				joined?.kind !== "room" || joined.publicEntry == null || joined.seat == null ||
				joined.publication == null
			) {
				continue;
			}
			const linked = rowOf(after, id);
			if (
				linked?.kind === "room" && linked.access != null && linked.publicEntry == null &&
				linked.publication === joined.publication &&
				conversationIdentity(linked) === conversationIdentity(joined) &&
				origin.identity === draftDestination(joined)
			) {
				origin.identity = draftDestination(linked);
			}
		}
	}
	stage(id: string, text: string): void {
		if (this.#stopped) throw new LocalRefusal("session-closed");
		const row = rowOf(this.#session.current, id);
		if (row == null) {
			throw new LocalRefusal("conversation-gone");
		}
		if (!this.#values.has(id)) {
			this.#origins.set(id, { identity: draftDestination(row), accepted: keptDraft(row, id), lost: new Set() });
		}
		this.#values.set(id, text);
	}
	flush(id: string): Promise<void> {
		const current = this.#jobs.get(id);
		if (current != null) return current;
		if (this.#failures.get(id)?.conflict) return Promise.reject(new DraftConflict());
		const job = Promise.resolve().then(() => this.#flush(id)).then(() => {
			this.#failures.delete(id);
		}, (error: unknown) => {
			// Only a write the link ended is written again over a new link.
			this.#failures.set(id, {
				text: refusalText(error),
				conflict: error instanceof DraftConflict,
				linkCaused: this.#session.linkEnded(error),
			});
			throw error;
		}).finally(() => {
			this.#jobs.delete(id);
			// A snapshot that ended the conflict may have come while this ran.
			this.endConflicts();
			this.#session.acquisitionChanged();
		});
		// The shared admission owner serializes revisions; other drafts settle independently.
		this.#jobs.set(id, job);
		return job;
	}
	async #flush(id: string): Promise<void> {
		let rebased = false;
		while (!this.#stopped) {
			const text = this.#values.get(id);
			if (text == null) return;
			const retained = this.#writes.get(id);
			if (retained != null) {
				await this.#complete(id, retained);
				continue;
			}
			const operation = crypto.randomUUID();
			this.#writes.set(id, { operation, text });
			// Raised at admission when another draft took the row's place.
			const competing = new DraftConflict();
			const writable = (snapshot: WorkspaceSnapshot) => {
				if (!this.#writesOver(snapshot, id, text)) throw competing;
			};
			const thread = draftThread(id);
			const args = thread == null ? [id, text] : [draftConv(id), text, thread];
			try {
				await this.#session.execute(
					operation,
					() => this.#session.command("setDraft", args, operation, writable),
					async (command) => {
						await command.result();
						this.#session.finish(command);
						this.#writes.delete(id);
						if (this.#values.get(id) === text) {
							this.#values.delete(id);
							this.#origins.delete(id);
						} else {
							const origin = this.#origins.get(id);
							if (origin != null) {
								origin.accepted = text;
								origin.lost.clear();
							}
						}
					},
				);
			} catch (error) {
				if (!this.#session.pending.includes(operation)) this.#writes.delete(id);
				// The session fences a draft write on the draft it was prepared
				// over, so the lost write landing later loses to this one. The
				// loop comes back here only on another lost link.
				if (LocalRefusal.is(error, "receipt-lost")) {
					this.#origins.get(id)?.lost.add(text);
					rebased = false;
					continue;
				}
				// An unrelated workspace edit can advance the revision, and the
				// workspace can change while a write waits for the link. Either
				// proves the write was not admitted. It is prepared once more over
				// what the session holds now, and admission checks the draft again.
				const moved = (error instanceof WorkspaceConflict && error !== competing) ||
					LocalRefusal.is(error, "command-selection-changed");
				if (moved && !rebased) {
					rebased = true;
					continue;
				}
				throw error;
			}
		}
	}
	/** Settle this tab's write the session held when its link was lost. Its
	 * completion clears it. A write that settles any other way, because another
	 * viewer retired it or its result expired, or whose record the session no
	 * longer holds, is let go, and the loop writes the text again. The session
	 * may hold the text it carried, so that write may replace it. */
	async #complete(id: string, retained: { operation: string; text: string }): Promise<void> {
		try {
			await this.#session.completeOperation(retained.operation);
		} catch (error) {
			if (!LocalRefusal.is(error, "receipt-lost")) throw error;
		}
		if (this.#writes.get(id) !== retained) return;
		this.#writes.delete(id);
		this.#origins.get(id)?.lost.add(retained.text);
	}
	/** Whether a write of `text` may replace the draft `snapshot` holds. It may
	 * over the draft the session last confirmed, over any write of this tab the
	 * session may hold, over the same text, and over an empty draft, which has no
	 * words to lose. Another tab's sent line can show here before the snapshot
	 * that clears its draft, so words typed next are staged over the old one. A
	 * draft another tab wrote since stays, and so does a conversation replaced
	 * under the same id. A row the snapshot does not hold is the session's to
	 * refuse. Admission reads this on every write, the first one over a new link
	 * among them. */
	#writesOver(snapshot: WorkspaceSnapshot, id: string, text: string): boolean {
		const row = rowOf(snapshot, id);
		const origin = this.#origins.get(id);
		if (row == null || origin == null) return true;
		const kept = keptDraft(row, id);
		return draftDestination(row) === origin.identity &&
			(kept === "" || kept === origin.accepted || origin.lost.has(kept) || kept === text);
	}
	/** Replace this one refused local edit with the accepted session text.
	 * The conflicting write never reached the session. A pending or uncertain
	 * write keeps its own recovery. */
	useSessionDraft(id: string): string | undefined {
		if (!this.#failures.get(id)?.conflict || this.#jobs.has(id) || this.#writes.has(id)) return;
		const row = rowOf(this.#session.current, id);
		if (row == null) return;
		this.#drop(id);
		this.#session.acquisitionChanged();
		return keptDraft(row, id);
	}
	/** Let go of the drafts of every conversation but those `kept`. Returns
	 * whether that dropped words the session is not known to hold. */
	retireAbsent(kept: readonly Pick<ConversationIntent, "id">[]): boolean {
		const absent = new Set([...this.#values.keys(), ...this.#failures.keys()].map((key) => draftConv(key)));
		for (const { id } of kept) absent.delete(id);
		let lost = false;
		for (const id of absent) {
			lost = this.holdsAlone(id) || lost;
			this.retire(id);
		}
		return lost;
	}
	/** Let go of every draft of the conversation `id`, its threads' among them. */
	retire(id: string): void {
		for (const key of new Set([id, ...this.#values.keys(), ...this.#failures.keys()])) {
			if (draftConv(key) === id) this.#drop(key);
		}
	}
	#drop(key: string): void {
		this.#failures.delete(key);
		this.#values.delete(key);
		this.#origins.delete(key);
	}
	stop(): void {
		this.#stopped = true;
	}
	async close(): Promise<void> {
		this.stop();
		await Promise.allSettled(this.#jobs.values());
		this.#values.clear();
		this.#failures.clear();
		this.#origins.clear();
		this.#writes.clear();
	}
}
