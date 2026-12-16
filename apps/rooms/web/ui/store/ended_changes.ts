// A change of this reader's whose receipt the session no longer holds ends once,
// on every line that shows it: the send, an edit of it, or its take-back.
import type { PageProjection } from "./projection.ts";
import { chatItem, deliver, updateItem } from "./items.ts";
import { convByPersistId } from "./convs.ts";
import { dirNick } from "./chrome.ts";
import { confirmSentOperations, copyShown, releaseSentLine } from "./sent_lines.ts";
import type { LinePlace } from "../../../lib/room/thread_line.ts";

/** What a send asked to say, in the conversation with durable id
 * `conversation`, at `place` when the line went to a thread or a session, and
 * how many files it posted with those words, when it posted any. */
export type SentWords = {
	readonly conversation: string;
	readonly text: string;
	readonly place?: LinePlace;
	readonly files?: number;
};

/** How a change ended: it went through, or it may not have, or it never went
 * out (`unsent`), with the words a line shows for that. A send that never went
 * out carries its own `words`, for when no bubble shows them. */
export type ChangeEnd =
	| { readonly committed: true }
	| { readonly committed: false; readonly refusal: string; readonly unsent?: true; readonly words?: SentWords };

/** End every line that holds `operation`. A send that went through or that
 * the room's copy already folded into is confirmed, one that never went out
 * failed, with its words shown failed when no bubble showed it, and any
 * other is unconfirmed with nothing to retry. An edit that
 * went through, or whose copy already shows its words, shows them, unless an
 * incoming change of the line replaced the words it edited, and any other
 * leaves the line editable with the refusal. A take-back that went through
 * hides the line, and any other is cleared with the refusal. */
export function endChange(projection: PageProjection, operation: string, end: ChangeEnd): void {
	if (end.committed) confirmSentOperations(projection, new Set([operation]));
	else if (!releaseSentLine(projection, operation, end.unsent !== true) && end.unsent && end.words != null) {
		unsentLine(projection, end.words);
	}
	const refusal = end.committed ? undefined : end.refusal;
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat") continue;
			const edit = item.pendingEdit;
			if (edit?.operation === operation) {
				const shown = copyShown(item, edit);
				updateItem(projection, key, item.id, {
					pendingEdit: undefined,
					editFailure: shown ? undefined : refusal,
					...(end.committed && item.text === edit.from ? { text: edit.text, edited: true } : {}),
				});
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

/** Show `words`, a send that never went out and that no bubble shows, as a
 * failed bubble in its conversation, in the thread it went to, so the person
 * keeps them. A page that reloaded since the send holds no other copy of them. */
function unsentLine(projection: PageProjection, words: SentWords): void {
	const row = convByPersistId(projection, words.conversation);
	if (row == null || words.text === "") return;
	deliver(projection, row.key, {
		...chatItem(projection, dirNick(projection, row.dir), words.text, true, "failed"),
		retryable: false,
		...(words.place == null ? {} : { place: words.place }),
	});
}
