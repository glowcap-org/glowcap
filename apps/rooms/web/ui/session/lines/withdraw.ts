// A withdrawal hides only its own line while the exact receipt settles. The
// accepted line is untouched until commitment, so refusal never restores a snapshot.
import * as state from "../../state/all.ts";
import type { RoomsTabParts } from "../tab.ts";
import type { RoomsSession } from "../session.ts";
import { refusalText } from "../../../../lib/text/failure.ts";

export async function withdrawLine(
	tab: RoomsTabParts,
	session: RoomsSession,
	key: string,
	id: number,
): Promise<void> {
	const store = tab.store;
	const row = state.getConv(store, key);
	const item = state.historyOf(store, key).find((line) => line.id === id);
	if (row == null || row.type === "directory" || item?.kind !== "chat" || item.lineId == null || item.withdrawn) {
		return;
	}
	if (item.withdrawal != null) {
		if (session.recoverable.includes(item.withdrawal)) await session.completeOperation(item.withdrawal);
		return;
	}
	const operation = crypto.randomUUID();
	const current = () => state.historyOf(store, key).find((line) => line.id === id);
	const patch = (fields: Partial<typeof item>) => {
		const now = current();
		if (now?.kind === "chat" && now.lineId === item.lineId && now.withdrawal === operation) {
			state.updateItem(store, key, id, fields);
		}
	};
	session.effects.reserve(operation, "withdrawLine", [row.persistId, String(item.lineId)]);
	state.updateItem(store, key, id, { withdrawal: operation, withdrawalFailure: undefined });
	try {
		await session.execute(
			operation,
			() => session.command("withdrawLine", [row.persistId, String(item.lineId)], operation),
			async (command) => {
				await command.result();
				patch({ withdrawn: true, withdrawal: undefined, withdrawalFailure: undefined });
				session.finish(command);
			},
		);
	} catch (error) {
		patch({
			withdrawal: session.pending.includes(operation) ? operation : undefined,
			withdrawalFailure: refusalText(error),
		});
		// The original line owns the refusal; do not repeat it in a toast.
	}
}
