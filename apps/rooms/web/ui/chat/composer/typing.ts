// The typing level a composer sends.

import { type AfterClock, realTimers } from "../../browser/after_clock.ts";
import { type Conv, conversationCarries } from "../../state/chat/conversation.ts";
import { TYPING_IDLE_MS, TYPING_RENEW_MS } from "../../../../lib/generated/application_data.ts";

/** One composer's typing level, as one conversation hears it.
 *
 * The level goes on at a keystroke and off when the member sends, pauses for
 * `TYPING_IDLE_MS`, or leaves. A draft that changes with no keystroke, kept
 * from earlier or put back after a refused send, is not typing. While the
 * level stays on it is said again every `TYPING_RENEW_MS`, because a reader
 * clears a flag nobody renewed. The renewal runs on the clock and not on a
 * keystroke, so it arrives before a reader's wait ends however the member's
 * keystrokes fall. */
class TypingSignal {
	readonly #send: (on: boolean) => void;
	readonly #clock: AfterClock;
	#on = false;
	#idle: (() => void) | null = null;
	#renewal: (() => void) | null = null;

	constructor(send: (on: boolean) => void, clock: AfterClock) {
		this.#send = send;
		this.#clock = clock;
	}

	note(typing: boolean, keystroke: boolean): void {
		if (typing && !keystroke) return;
		this.#idle?.();
		this.#idle = null;
		if (typing !== this.#on) this.#tell(typing);
		if (typing) this.#idle = this.#clock.after(TYPING_IDLE_MS, () => this.#tell(false));
	}

	/** The composer left this conversation. A level still on is owed its stop. */
	close(): void {
		this.note(false, false);
	}

	#tell(on: boolean): void {
		this.#renewal?.();
		this.#renewal = null;
		this.#on = on;
		this.#send(on);
		if (on) this.#renewal = this.#clock.after(TYPING_RENEW_MS, () => this.#tell(true));
	}
}

/** Whether a composer may say its member is typing in `conv`: it holds the
 * caret and a draft, the conversation hears typing, and a direct line is up.
 * Changing a line already said is not typing, because no line follows it. */
export function composerSpeaks(
	conv: Conv | null,
	composer: { enabled: boolean; focused: boolean; changing: number | undefined; draft: string },
): boolean {
	return composer.enabled && composer.focused && conv !== null &&
		(conv.type !== "dm" || conv.line.state === "live") &&
		composer.changing === undefined && composer.draft.trim() !== "" && conversationCarries(conv, "typing");
}

/** A composer's typing across the conversations it shows, one signal each.
 * A stop names the conversation that heard the start, whichever one is on
 * screen when it is sent. */
export class ComposerTyping {
	readonly #send: (conversation: string, on: boolean) => void;
	readonly #clock: AfterClock;
	#conversation: string | null = null;
	#signal: TypingSignal | null = null;

	constructor(send: (conversation: string, on: boolean) => void, clock: AfterClock = realTimers) {
		this.#send = send;
		this.#clock = clock;
	}

	/** What the composer shows now. `typing` says whether it may speak for
	 * the draft: focused, with text, in a conversation that hears typing.
	 * `keystroke` says the member just edited that draft. */
	note(conversation: string | null, typing: boolean, keystroke: boolean): void {
		if (conversation !== this.#conversation) {
			this.close();
			this.#conversation = conversation;
			if (conversation != null) {
				this.#signal = new TypingSignal((on) => this.#send(conversation, on), this.#clock);
			}
		}
		this.#signal?.note(typing, keystroke);
	}

	/** The composer is gone, or showing another conversation. */
	close(): void {
		this.#signal?.close();
		this.#signal = null;
		this.#conversation = null;
	}
}
