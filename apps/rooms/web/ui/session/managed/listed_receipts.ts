// The receipts this page listed from the session's inventory: the ones startup
// adopts, the sends the session never sent, and every held one an inventory
// read showed open. A listed receipt that leaves the inventory while this page
// holds it, waiting on a decision, was released or ended in another window, and
// the page ends it as handled there.
import type { ManagedOperation } from "./operation.ts";
import type { EffectView } from "./model.ts";
import { restoreEffects } from "./recovery.ts";
import { UnsentReceipts } from "./unsent_receipts.ts";

type Recovery = Parameters<typeof restoreEffects>[0];

/** What the listing reaches of the page's held receipts. */
export interface ListedPort extends Omit<Recovery, "port" | "known" | "unsent"> {
	/** The page's link, read when a pass starts. */
	link(): Recovery["port"];
	/** Whether startup's adoption may resolve receipts now. */
	adopts(): boolean;
	/** Whether this page holds a record of `id`. */
	held(id: string): boolean;
	/** Whether this page holds `id` waiting on a decision, with no work of its
	 * own running on it. */
	undecided(id: string): boolean;
	/** End `id`, which another window released or ended. */
	elsewhere(id: string): void;
	changed(): void;
}

export class ListedReceipts {
	/** What each send the session never sent, held by no record here, asked. */
	readonly unsent = new UnsentReceipts();
	/** The receipts an inventory read showed open while this page held them. */
	readonly #listed = new Set<string>();
	/** Startup's adoption of receipts has begun and has not yet finished. */
	#adopting = false;
	readonly #port: ListedPort;
	constructor(port: ListedPort) {
		this.#port = port;
	}
	/** Adopt the receipts the session holds that this page has no record of, as
	 * startup does once, when the page's access may resolve them. A lost link
	 * leaves the rest to `resumeRestore`, and so does an access not yet known
	 * because the link was lost before the page learned it. */
	async restore(): Promise<void> {
		this.#adopting = true;
		await this.resumeRestore();
	}
	/** Go on with startup's adoption over the newest link, after a lost one ended
	 * it. Once a pass finishes, there is nothing left to adopt. */
	async resumeRestore(): Promise<void> {
		if (!this.#adopting || !this.#port.adopts()) return;
		const port = this.#port;
		const finished = await restoreEffects({
			port: port.link(),
			orphan: port.orphan,
			finish: port.finish,
			complete: port.complete,
			report: port.report,
			known: (id) => port.held(id) || this.unsent.has(id),
			retain: (operation: ManagedOperation) => {
				port.retain(operation);
				this.#listed.add(operation.id);
			},
			unsent: (id, intent) => {
				this.unsent.note(id, intent);
				this.#listed.add(id);
			},
		});
		if (finished) this.#adopting = false;
		port.changed();
	}
	/** Whether this page listed `id` from the session's inventory. */
	has(id: string): boolean {
		return this.#listed.has(id);
	}
	/** The session's inventory reads as `rows` now. A listed receipt it no
	 * longer holds open, that this page still holds undecided or as never sent,
	 * was handled in another window. A held one it holds open is listed. */
	inventory(rows: readonly EffectView[]): void {
		const open = new Set(rows.flatMap((row) => row.released ? [] : [row.operation]));
		for (const id of [...this.#listed]) {
			if (open.has(id)) continue;
			this.#listed.delete(id);
			if (this.unsent.has(id) || this.#port.undecided(id)) this.#port.elsewhere(id);
		}
		for (const id of open) if (this.#port.held(id) || this.unsent.has(id)) this.#listed.add(id);
	}
	/** The change `id` ended here, so a later read that misses it says nothing. */
	forget(id: string): void {
		this.#listed.delete(id);
		this.unsent.forget(id);
	}
}
