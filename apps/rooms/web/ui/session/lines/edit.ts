// Pending text is a presentation layer over the accepted line. A refusal drops
// only that layer. An incoming update wins over an older local completion.
import * as state from "../../state/all.ts";
import type { RoomsTabParts } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { ResultExpired } from "../changes/operation.ts";
import { admissionRefusal } from "../../state/joining/admission_feedback.ts";
import { saidOnLine } from "./send_refusals.ts";

/** Edit line `id` of `key` to `text`. Returns once the edit went through, which
 * it did when only its result expired. The line shows a refusal, unless that
 * is a wait to count down. */
export async function editLine(
	tab: RoomsTabParts,
	session: RoomsSession,
	key: string,
	id: number,
	text: string,
): Promise<void> {
	const store = tab.store;
	const row = state.getConv(store, key);
	const item = state.historyOf(store, key).find((line) => line.id === id);
	if (row == null || row.type === "directory" || item?.kind !== "chat" || item.lineId == null || !item.held) {
		throw new LocalRefusal("message-gone");
	}
	if (item.pendingEdit != null) {
		if (item.pendingEdit.text !== text) {
			throw new LocalRefusal("message-edit-unfinished");
		}
		await session.completeOperation(item.pendingEdit.operation);
		return;
	}
	const operation = crypto.randomUUID();
	const args = [row.persistId, String(item.lineId), text];
	session.effects.reserve(operation, "editLine", args);
	const current = () => state.historyOf(store, key).find((line) => line.id === id);
	state.updateItem(store, key, id, { pendingEdit: { operation, text }, editFailure: undefined });
	let installed = current();
	const patch = (committed: boolean, failure?: string) => {
		const now = current();
		if (now?.kind !== "chat" || now.lineId !== item.lineId || now.pendingEdit?.operation !== operation) return;
		const untouched = now === installed;
		state.updateItem(store, key, id, {
			pendingEdit: !committed && session.pending.includes(operation) ? now.pendingEdit : undefined,
			editFailure: failure,
			...(committed && untouched ? { text, edited: true } : {}),
		});
		if (untouched) installed = current();
	};
	try {
		await session.press(
			operation,
			({ command }) => command("editLine", args, operation),
			async (command) => {
				await command.result();
				patch(true);
				session.finish(command);
			},
		);
	} catch (error) {
		// A wait is counted down where the change was sent from. The line owns
		// any other refusal, including an unknown retained outcome.
		const counted = admissionRefusal(error)?.retryAfterMs != null;
		patch(false, counted ? undefined : refusalText(error));
		// The session may have ended the change on its line first, reason and all.
		const now = current();
		if (counted && now?.kind === "chat" && now.lineId === item.lineId && now.pendingEdit == null) {
			state.updateItem(store, key, id, { editFailure: undefined });
		}
		if (error instanceof ResultExpired) return;
		if (!counted) saidOnLine(error);
		throw error;
	}
}
