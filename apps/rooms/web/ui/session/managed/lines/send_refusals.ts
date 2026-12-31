// Why a message was refused, said once and where the reader will meet it: the
// wait its composer counts down, the reason on its line, or a notice.
import {
	admissionRefusal,
	clearRefusal,
	failureNow,
	remaining,
	rememberRefusal,
} from "../../../rooms/admission_feedback.ts";
import { messageRefusedIn } from "../../../../../lib/text/conversation.ts";
import { refusalText } from "../../../../../lib/text/failure.ts";
import { convCalled } from "../../../content/text.ts";
import type { Conv } from "../../../rooms/conversation.ts";
import type { PageProjection } from "../../../store/projection.ts";
import * as store from "../../../store.ts";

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
export function sendRefusals(projection: PageProjection) {
	const act = (key: string) => `send:${key}`;
	/** Whether the reader can see `row`, and not the phone's list over it. */
	const seen = (row: Conv) => {
		const state = projection.get();
		return state.activeKey === row.key && !(state.mobile && state.listScreen);
	};
	/** Raise a notice of what became of a message in `row`, by name once the
	 * reader is elsewhere. */
	function notice(row: Conv | null, error: unknown): void {
		const why = refusalText(error);
		if (row == null || seen(row)) return void store.toast(projection, "failure", why);
		const where = convCalled(row);
		store.toast(projection, "failure", messageRefusedIn(where, why));
	}
	return {
		notice,
		/** Say why a message sent or changed from `key` was refused. */
		say(row: Conv, key: string, error: unknown): void {
			const open = store.getConv(projection, row.key) != null;
			// A thread can close over its line and its composer, so a notice says
			// its reason too.
			const inThread = store.draftThread(key) != null;
			const onItsLine = !inThread && lineSays(error);
			// Its line gives a reason with no time to count down, so the composer
			// does not repeat it.
			const waits = open && !(onItsLine && admissionRefusal(error)?.retryAfterMs == null) &&
				rememberRefusal(projection, act(key), error);
			const said = !inThread && (waits || onItsLine);
			if (!seen(row) || !said) notice(row, error);
		},
		/** Seconds the composer still waits before it may send. */
		waitOf: (key: string) => remaining(projection.get().actionRefusals.get(act(key))),
		/** Refuse a line while the composer it came from waits. */
		holdToWait(key: string): void {
			const wait = projection.get().actionRefusals.get(act(key));
			if (wait != null && remaining(wait) > 0) throw failureNow(wait);
		},
		clear: (key: string) => clearRefusal(projection, act(key)),
	};
}
