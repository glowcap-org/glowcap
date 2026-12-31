// Pending text is a presentation layer over the accepted line. A refusal drops
// only that layer. An incoming update wins over an older local completion.
import * as store from "../../../store.ts";
import type { RoomsPageContext } from "../../../page.ts";
import type { ManagedRoomsSession } from "../session.ts";
import { LocalRefusal, refusalText } from "../../../../../lib/text/failure.ts";
import { ResultExpired } from "../changes/operation.ts";
import { admissionRefusal } from "../../../rooms/admission_feedback.ts";
import { saidOnLine } from "./send_refusals.ts";

/** Edit line `id` of `key` to `text`. Returns once the edit went through, which
 * it did when only its result expired. The line shows a refusal, unless that
 * is a wait to count down. */
export async function editLine(
	page: RoomsPageContext,
	session: ManagedRoomsSession,
	key: string,
	id: number,
	text: string,
): Promise<void> {
	const projection = page.projection;
	const row = store.getConv(projection, key);
	const item = store.historyOf(projection, key).find((line) => line.id === id);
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
	const current = () => store.historyOf(projection, key).find((line) => line.id === id);
	store.updateItem(projection, key, id, { pendingEdit: { operation, text }, editFailure: undefined });
	let installed = current();
	const patch = (committed: boolean, failure?: string) => {
		const now = current();
		if (now?.kind !== "chat" || now.lineId !== item.lineId || now.pendingEdit?.operation !== operation) return;
		const untouched = now === installed;
		store.updateItem(projection, key, id, {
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
			store.updateItem(projection, key, id, { editFailure: undefined });
		}
		if (error instanceof ResultExpired) return;
		if (!counted) saidOnLine(error);
		throw error;
	}
}
