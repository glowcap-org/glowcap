// Ephemeral typing has one latest level per conversation and one call in
// flight, so a selection change releases the old sender once its last call has
// ended. A line ends its author's typing where it arrives, so typing waits
// for a line on its way. A rate-limited level waits out the room's stated delay
// and is sent again unless a newer one replaced it, and any other refusal ends
// typing for that conversation. A sender belongs to the link it was opened
// over: a start lost with a connection is asked for again by the next
// keystroke, and a stop lost with one is sent again over the next link.
import { roomsErrorIn } from "../../../../lib/error_codes.ts";
import { connectionLost } from "../../../../lib/text/failure.ts";
import type { RoomsManagedTyping } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { AfterClock } from "../../browser/after_clock.ts";
import { type LinkPort, type Stamp, stampOf } from "../link/link_port.ts";

/** Where a typing refusal is reported. */
export const TYPING_SOURCE = "typing";

interface Level {
	readonly id: string;
	readonly selected: string;
	readonly on: boolean;
}

/** The conversation and selection a refusal ended typing for. */
function refusedKey(id: string, selected: string): string {
	return JSON.stringify([id, selected]);
}

export class SessionTyping {
	readonly #port: LinkPort;
	readonly #clock: AfterClock;
	/** The latest level each conversation still has to hear, oldest first. */
	readonly #desired = new Map<string, Level>();
	/** The level each conversation's composer asked for last, until the
	 * conversation hears a stop. A line that settles reads it. */
	readonly #asked = new Map<string, Level>();
	/** Conversations with a line on its way. */
	readonly #lineOut = new Set<string>();
	/** The open sender, over the current link. */
	#sender: { id: string; selected: string; handle: RoomsManagedTyping; stamp: Stamp } | null = null;
	#running: Promise<void> | null = null;
	/** Ends the rate-limit wait now. */
	#wake: (() => void) | null = null;
	#stopped = false;
	#failed: string | null = null;
	constructor(link: LinkPort, clock: AfterClock) {
		this.#port = link;
		this.#clock = clock;
	}
	/** Handles held over the link: the open sender, if any. */
	get resources(): number {
		return this.#sender == null ? 0 : 1;
	}
	/** A new link replaced the old, so the sender over it is released. A level
	 * already on its way keeps what it uses. A stop not yet heard is sent again
	 * over the new link, because no keystroke asks for it again. */
	relink(): Promise<void> {
		this.#sender?.handle.free();
		this.#sender = null;
		const owed = [...this.#asked.values()].filter((level) => !level.on && !this.#lineOut.has(level.id));
		return Promise.all(owed.map((level) => this.set(level.id, level.selected, false))).then(() => {});
	}
	/** A line is leaving conversation `id`. The composer sends one at a time.
	 * A level not yet sent waits with it. */
	lineLeft(id: string): void {
		this.#lineOut.add(id);
		this.#desired.delete(id);
	}
	/** The line from conversation `id` landed there, or did not, and the level
	 * its composer asked for last is read now. A line that lands was the stop,
	 * even for a start still on its way when the line left: the session
	 * forwards what one source is asked in the order it was asked, so that start
	 * reaches the conversation ahead of the line. A member typing a newer draft
	 * is said again, because the line ended what was said before it. A line the
	 * room refused stopped nothing, so the level asked for is sent either way. */
	lineSettled(id: string, landed: boolean): Promise<void> {
		if (!this.#lineOut.delete(id)) return Promise.resolve();
		const asked = this.#asked.get(id);
		if (asked == null) return Promise.resolve();
		if (landed && !asked.on) {
			this.#asked.delete(id);
			return Promise.resolve();
		}
		return this.set(asked.id, asked.selected, asked.on);
	}
	/** A line typing did not wait for landed in conversation `id`. It ends
	 * typing the same way, so a member still typing is said again. */
	lineLanded(id: string): Promise<void> {
		const asked = this.#asked.get(id);
		return asked?.on === true ? this.set(asked.id, asked.selected, true) : Promise.resolve();
	}
	/** Conversation `id` is gone. Nothing it was owed is sent. */
	forget(id: string): void {
		this.#lineOut.delete(id);
		this.#desired.delete(id);
		this.#asked.delete(id);
	}
	set(id: string, selected: string, on: boolean): Promise<void> {
		if (this.#stopped || this.#failed === refusedKey(id, selected)) return Promise.resolve();
		const level = { id, selected, on };
		this.#asked.set(id, level);
		if (this.#lineOut.has(id)) return Promise.resolve();
		// A newer level takes its conversation's place at the back, so a stop
		// owed to another conversation is sent first.
		this.#desired.delete(id);
		this.#desired.set(id, level);
		// One caller owns the refusal; keystrokes joining this drain do not
		// each publish the same failure when its shared request settles.
		if (this.#running != null) {
			return this.#running.catch(() => {
				// tolerant: the initiating caller reports this shared typing failure once.
			});
		}
		return this.#running = this.#drain().finally(() => {
			this.#running = null;
		});
	}
	async #drain(): Promise<void> {
		let failure: unknown;
		while (!this.#stopped) {
			const [desired] = this.#desired.values();
			if (desired == null) break;
			this.#desired.delete(desired.id);
			if (refusedKey(desired.id, desired.selected) === this.#failed) continue;
			try {
				if (this.#sender?.id !== desired.id || this.#sender.selected !== desired.selected) {
					this.#sender?.handle.free();
					this.#sender = null;
					const { handle, link } = await this.#port.over(async (link) => {
						const handle: RoomsManagedTyping = await link.workspace.typingSender(
							desired.id,
							desired.selected,
						);
						return { handle, link };
					});
					if (this.#stopped) {
						handle.free();
						return;
					}
					if (!this.#port.isCurrent(link)) {
						// The link was replaced while the sender opened, so the sender
						// goes with it, as a level lost with its connection does.
						handle.free();
						continue;
					}
					this.#sender = { id: desired.id, selected: desired.selected, handle, stamp: stampOf(link) };
				}
				// The sender may have taken a while to open. A line that left
				// meanwhile holds the level, and a newer level or a conversation
				// that is gone leaves nothing of it to send.
				if (this.#lineOut.has(desired.id) || this.#asked.get(desired.id) !== desired) continue;
				const sender = this.#sender;
				await this.#port.overStamped(sender.stamp, () => sender.handle.set(desired.on));
				if (!desired.on && this.#asked.get(desired.id) === desired) this.#asked.delete(desired.id);
			} catch (error) {
				if (connectionLost(error)) {
					// tolerant: the sender goes with its link, unless the new link's
					// resend already released it. A start comes again with the next
					// keystroke. A stop stays owed until it is heard, and each new link
					// sends the stops still owed (`relink`).
					this.#sender?.handle.free();
					this.#sender = null;
					continue;
				}
				const delay = roomsErrorIn(error)?.retryAfterMs ?? null;
				if (delay != null) {
					// A level the room asked to hear again later is sent again
					// while it is still the one asked for. A line that left
					// meanwhile holds it.
					if (!this.#lineOut.has(desired.id) && this.#asked.get(desired.id) === desired) {
						this.#desired.set(desired.id, desired);
					}
					if (this.#desired.size > 0) await this.#wait(delay);
					continue;
				}
				this.#failed = refusedKey(desired.id, desired.selected);
				failure ??= error;
			}
		}
		if (failure != null) throw failure;
	}
	#wait(ms: number): Promise<void> {
		return new Promise((resume) => {
			const cancel = this.#clock.after(ms, resume);
			this.#wake = () => {
				cancel();
				resume();
			};
		});
	}
	stop(): void {
		this.#stopped = true;
		this.#wake?.();
		this.#desired.clear();
		this.#asked.clear();
	}
	async close(): Promise<void> {
		this.stop();
		try {
			await this.#running;
		} finally {
			this.#sender?.handle.free();
			this.#sender = null;
		}
	}
}
