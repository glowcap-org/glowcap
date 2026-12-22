// A change of this reader's whose receipt the session no longer holds ends once,
// on every line that shows it: the send, an edit of it, or its take-back.
import type { PageProjection } from "./projection.ts";
import { updateItem } from "./items.ts";
import { confirmSentOperations, releaseSentLine } from "./sent_lines.ts";

/** How a change ended: it went through, or it did not or may not have, with the
 * words a line shows for that. */
export type ChangeEnd = { readonly committed: true } | {
	readonly committed: false;
	readonly refusal: string;
	/** The session answered that the change never left. */
	readonly notSent?: boolean;
};

/** End every line that holds `operation`. A send that went through is
 * confirmed, one that never left has failed, and any other is unconfirmed.
 * An edit that went through drops its pending text, because the room's copy
 * of the line carries it, and one that may not have leaves the line editable
 * with the refusal. A take-back that went through hides the line, and one that
 * may not have is cleared with the refusal. */
export function endChange(projection: PageProjection, operation: string, end: ChangeEnd): void {
	if (end.committed) confirmSentOperations(projection, new Set([operation]));
	else releaseSentLine(projection, operation, end.notSent ? end.refusal : undefined);
	const refusal = end.committed ? undefined : end.refusal;
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat") continue;
			if (item.pendingEdit?.operation === operation) {
				updateItem(projection, key, item.id, { pendingEdit: undefined, editFailure: refusal });
			}
			if (item.withdrawal === operation) {
				updateItem(projection, key, item.id, {
					withdrawal: undefined,
					withdrawalFailure: refusal,
					...(end.committed ? { withdrawn: true } : {}),
				});
			}
		}
	}
}
