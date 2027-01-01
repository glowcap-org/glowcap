// Why a message was refused, said once and where the reader will meet it: the
// wait its composer counts down, the reason on its line, or a notice.
import {
	admissionRefusal,
	clearRefusal,
	failureNow,
	remaining,
	rememberRefusal,
} from "../../state/joining/admission_feedback.ts";
import { messageRefusedIn } from "../../../../lib/text/conversation.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { convCalled } from "../../content/text.ts";
import type { Conv } from "../../state/chat/conversation.ts";
import type { RoomsStore } from "../../state/store.ts";
import * as state from "../../state/all.ts";

/** Refusals their own line gives the reason for. */
const onLine = new WeakSet<Error>();

/** The line `error` refused gives its reason. */
export function saidOnLine(error: unknown): void {
	if (error instanceof Error) onLine.add(error);
}

/** Whether a line gives the reason of `error`, so nothing else has to. */
export function lineSays(error: unknown): boolean {
	return error instanceof Error && onLine.has(error);
}

/** Each `key` names a composer, by its conversation and thread. */
export function sendRefusals(store: RoomsStore) {
	const act = (key: string) => `send:${key}`;
	/** Whether the reader can see `row`, and not the phone's list over it. */
	const seen = (row: Conv) => {
		const now = store.get();
		return now.activeKey === row.key && !(now.mobile && now.listScreen);
	};
	/** Raise a notice of what became of a message in `row`, by name once the
	 * reader is elsewhere. */
	function notice(row: Conv | null, error: unknown): void {
		const why = refusalText(error);
		if (row == null || seen(row)) return void state.toast(store, "failure", why);
		const where = convCalled(row);
		state.toast(store, "failure", messageRefusedIn(where, why));
	}
	return {
		notice,
		/** Say why a message sent or changed from `key` was refused. */
		say(row: Conv, key: string, error: unknown): void {
			const open = state.getConv(store, row.key) != null;
			// A thread can close over its line and its composer, so a notice says
			// its reason too.
			const inThread = state.draftThread(key) != null;
			const onItsLine = !inThread && lineSays(error);
			// Its line gives a reason with no time to count down, so the composer
			// does not repeat it.
			const waits = open && !(onItsLine && admissionRefusal(error)?.retryAfterMs == null) &&
				rememberRefusal(store, act(key), error);
			const said = !inThread && (waits || onItsLine);
			if (!seen(row) || !said) notice(row, error);
		},
		/** Seconds the composer still waits before it may send. */
		waitOf: (key: string) => remaining(store.get().actionRefusals.get(act(key))),
		/** Refuse a line while the composer it came from waits. */
		holdToWait(key: string): void {
			const wait = store.get().actionRefusals.get(act(key));
			if (wait != null && remaining(wait) > 0) throw failureNow(wait);
		},
		clear: (key: string) => clearRefusal(store, act(key)),
	};
}
