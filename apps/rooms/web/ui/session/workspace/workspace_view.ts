// Display data can survive a broken link. A confirmation cannot survive
// a known gap, and a withdrawn grant must also lose its display data.
import { permitted, type UseView } from "../../state/access.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { indexAcceptedConversations } from "../conversation_lookup.ts";
import type { SessionDrafts } from "../lines/drafts.ts";
import type { LinkClock } from "../link/link.ts";
import type { RoomsManagedObservation } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { type ConfirmedWorkspace, type ObservationView, type WorkspaceSnapshot } from "../model.ts";

const MAX_AGE_MS = 30_000;
const NO_ACCESS: UseView = Object.freeze({ status: "outOfScope" });

/** Start the age bound before asking. A slow reply never buys extra time. */
export async function confirmWorkspace(
	observation: RoomsManagedObservation,
	clock: LinkClock,
	signal: AbortSignal,
	cursor?: Uint8Array,
): Promise<ConfirmedWorkspace> {
	// Back off between raced reads and resample access before trying again.
	let delay = 25;
	while (!signal.aborted) {
		const checkedAt = clock.now();
		const view: Omit<ConfirmedWorkspace, "checkedAt"> | null = await observation.confirmed(cursor);
		if (signal.aborted) break;
		if (view !== null) return { ...view, checkedAt };
		await new Promise<void>((resolve) => {
			const resume = () => {
				cancel();
				signal.removeEventListener("abort", resume);
				resolve();
			};
			const cancel = clock.after(delay, resume);
			signal.addEventListener("abort", resume, { once: true });
		});
		delay = Math.min(1_000, delay * 2);
		cursor = undefined;
	}
	throw new LocalRefusal("session-closed");
}

// A readiness waiter can leave independently while the link still needs
// the answer. Report a failed poll only to waiters that joined that poll.
interface Renewal {
	readonly done: Promise<void>;
	error?: unknown;
}

interface Confirmation {
	readonly source: UseView;
	readonly cursor: Uint8Array;
	checkedAt: number;
	pending?: Renewal;
}

export class WorkspaceView {
	#snapshot: WorkspaceSnapshot | null = null;
	#withdrawal = 0;
	#confirmation: Confirmation | null = null;
	#refreshing = false;

	get snapshot() {
		return this.#snapshot;
	}
	get access(): UseView {
		return this.#confirmation?.source ?? NO_ACCESS;
	}
	get withdrawal() {
		return this.#withdrawal;
	}
	invalidate(): void {
		this.#refreshing = true;
	}
	expired(now: number): boolean {
		if (this.#refreshing || this.#snapshot == null || this.#confirmation == null) return false;
		const age = now - this.#confirmation.checkedAt;
		return age < 0 || age >= MAX_AGE_MS;
	}
	freshness(now: number): "waiting" | "current" | "stale" | "unavailable" {
		if (this.#confirmation == null) return "waiting";
		if (this.#snapshot == null) return "unavailable";
		return this.#refreshing || this.expired(now) ? "stale" : "current";
	}

	/** Link probes and readiness checks share a poll. Only continuity on this
	 * exact receiver renews the view. Its parked receive owns changed data. */
	renew(
		clock: LinkClock,
		poll: (cursor: Uint8Array) => Promise<ObservationView>,
		withdrawn: () => void,
		changed: () => void,
	): Renewal | null {
		const held = this.#confirmation;
		if (!held) return null;
		if (held.pending) return held.pending;
		const { cursor } = held;
		const now = clock.now();
		const done = poll(cursor).then((update) => {
			delete held.pending;
			if (held !== this.#confirmation) return;
			// A command may have advanced content while this poll was in
			// flight. It cannot overrule a denial on the same receiver.
			if (!permitted(update.source, "observeWorkspace")) {
				this.#withdraw({ source: update.source, cursor: update.cursor, checkedAt: now });
				withdrawn();
				changed();
				return;
			}
			if (this.#refreshing) return;
			if (
				update.changed || update.resync || update.cursor.length !== cursor.length ||
				!cursor.every((byte, i) => byte === update.cursor[i])
			) {
				this.invalidate();
				changed();
			} else {
				// An early health check need not wake every page listener.
				const expired = this.expired(clock.now());
				held.checkedAt = now;
				if (expired) changed();
			}
		});
		const renewal: Renewal = { done };
		held.pending = renewal;
		void done.catch((error) => {
			if (held.pending === renewal) delete held.pending;
			if (held !== this.#confirmation || !this.expired(clock.now())) return;
			renewal.error = error;
			changed();
		});
		return renewal;
	}

	// A probe can withdraw data, but only a receiver can publish a snapshot.
	// Replacing the confirmation also fences every pending poll on the old one.
	#withdraw(confirmation: Confirmation | null): void {
		this.#withdrawal++;
		this.#snapshot = null;
		this.#confirmation = confirmation;
		this.#refreshing = false;
	}
	close(): void {
		this.#withdraw(null);
	}

	/** Prepare the index before replacing any state. A failed adoption
	 * leaves the previous view and its link intact. */
	publish({ source, snapshot, checkedAt, cursor }: ConfirmedWorkspace, drafts: SessionDrafts): void {
		const confirmation = { source, cursor, checkedAt };
		if (snapshot == null) return this.#withdraw(confirmation);
		this.accept(snapshot, drafts);
		this.#confirmation = confirmation;
		// A command may already have seen a later revision. Its matching
		// receive must still confirm the new cursor and access.
		this.#refreshing = this.#snapshot !== snapshot;
	}

	/** Command reads and verified updates share one revision fence.
	 * Reading content alone never extends the access confirmation. */
	accept(snapshot: WorkspaceSnapshot, drafts: SessionDrafts): WorkspaceSnapshot {
		const accepted = this.#snapshot;
		if (accepted != null && BigInt(snapshot.revision) < BigInt(accepted.revision)) return accepted;
		indexAcceptedConversations(snapshot);
		drafts.followRoomLinks(accepted, snapshot);
		if (this.#confirmation && accepted?.revision !== snapshot.revision) this.invalidate();
		this.#snapshot = snapshot;
		return snapshot;
	}
}
