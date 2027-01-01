// What a toast says, how it is classed, and how long it stands.

export type ToastKind = "success" | "failure" | "warning";

export interface ToastNotice {
	id: number;
	kind: ToastKind;
	text: string;
	/** When it was raised last, in the order notices were raised. */
	raised: number;
}

/** The least time each kind stands. A success confirms what the reader just
 * did. A failure or a warning is news, so it waits for an eye that was
 * elsewhere. */
const LEAST_MS: Record<ToastKind, number> = { success: 4000, warning: 7000, failure: 7000 };
/** Time to find a notice, then to read each character of it. */
const NOTICE_MS = 1500;
const CHARACTER_MS = 60;
/** The stack folds a longer text behind its own control, so more time buys
 * nothing. */
const MOST_MS = 12_000;

/** The time one notice has left. It runs only while nothing holds it. */
export class NoticeStay {
	readonly #holds = new Set<string>();
	#deadline = 0;
	#armed: ReturnType<typeof setTimeout> | undefined;
	#left: number;
	readonly #leave: () => void;
	constructor(left: number, leave: () => void, holds: readonly string[] = []) {
		this.#left = left;
		this.#leave = leave;
		for (const reason of holds) this.#holds.add(reason);
		if (this.#holds.size === 0) this.#arm();
	}
	#arm(): void {
		this.#deadline = Date.now() + this.#left;
		this.#armed = setTimeout(this.#leave, this.#left);
	}
	hold(reason: string): void {
		if (this.#holds.size === 0) {
			clearTimeout(this.#armed);
			this.#left = Math.max(0, this.#deadline - Date.now());
		}
		this.#holds.add(reason);
	}
	resume(reason: string): void {
		if (this.#holds.delete(reason) && this.#holds.size === 0) this.#arm();
	}
	stop(): void {
		clearTimeout(this.#armed);
	}
}

/** How long a notice stands before it leaves on its own. */
export function toastTime(kind: ToastKind, text: string): number {
	return Math.min(MOST_MS, Math.max(LEAST_MS[kind], NOTICE_MS + text.length * CHARACTER_MS));
}
