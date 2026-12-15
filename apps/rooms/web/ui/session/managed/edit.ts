// Pending text is a presentation layer over the accepted line. A refusal drops
// only that layer. An incoming update wins over an older local completion.
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { Committed } from "./committed.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { ResultExpired } from "./operation.ts";

/** Edit line `id` of `key` to `text`, running `after` once the edit commits.
 * Says whether the edit went through, which it did without `after` running
 * when its result expired. */
export async function editLine(
	page: RoomsPageContext,
	session: ManagedRoomsSession,
	key: string,
	id: number,
	text: string,
	after: (committed: Committed) => Promise<void> = () => Promise.resolve(),
): Promise<boolean> {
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
		return await session.completeOperation(item.pendingEdit.operation);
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
			async (command, committed) => {
				// Run again over the next link when a loss ends `after`, the edit is
				// shown once and its receipt stays finished.
				if (!command.finished) {
					await command.result();
					patch(true);
					session.finish(command);
				}
				await after(committed);
			},
		);
		return true;
	} catch (error) {
		patch(false, refusalText(error));
		// The line owns this refusal, including an unknown retained outcome.
		return error instanceof ResultExpired;
	}
}
