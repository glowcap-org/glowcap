// A line this reader sent, named by its commit receipt and settled by result
// acquisition, with the room's echo of it folded into the one bubble.

import type { HistoryCoordinate } from "../conversation.ts";
import type { PageProjection } from "./projection.ts";
import { foldLine, historyOf, lineByCoordinate, lineByLineId, updateItem } from "./items.ts";

/** The room's names for a committed send. */
interface SentLineReceipt {
	id?: number;
	history?: HistoryCoordinate | null;
}

/** Commit observation proves delivery before returned names or controls can be
 * read. Consume the operation association without inventing either identity. */
export function confirmSentOperations(projection: PageProjection, operations: ReadonlySet<string>): void {
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat" || item.operation == null || !operations.has(item.operation)) continue;
			updateItem(projection, key, item.id, {
				state: undefined,
				awaitingReceipt: undefined,
				correlation: item.correlation ?? item.operation,
				operation: undefined,
				retryable: undefined,
				unsent: undefined,
			});
		}
	}
}

/** Whether a line on this page holds the send `operation` names. */
export function sentLineShown(projection: PageProjection, operation: string): boolean {
	for (const history of projection.get().histories.values()) {
		if (history.some((item) => item.kind === "chat" && item.operation === operation)) return true;
	}
	return false;
}

/** Settle delivery after acquisition. Only an acquired live field permits a
 * numeric name. Archive coordinates remain exact after membership retirement. */
export function confirmSentLine(
	projection: PageProjection,
	key: string,
	id: number,
	receipt: SentLineReceipt & { held: boolean },
): void {
	const history = historyOf(projection, key);
	const original = history.find((item) => item.id === id && item.kind === "chat");
	if (original?.kind !== "chat") return;
	const conversation = projection.get().convs.get(key);
	// An ended notice can retire membership before the next workspace snapshot.
	const liveId = conversation?.type === "room" && conversation.membership !== "joined" ? undefined : receipt.id;
	const echo = receipt.history != null
		? lineByCoordinate(history, receipt.history)
		: liveId == null
		? undefined
		: lineByLineId(history, liveId);
	const named = {
		state: undefined,
		awaitingReceipt: undefined,
		operation: undefined,
		correlation: liveId != null || receipt.history != null ? undefined : original.correlation ?? original.operation,
		retryable: undefined,
		unsent: undefined,
		// An archive match may already have a live name from the current
		// membership. An older receipt cannot take that identity away.
		lineId: liveId ?? echo?.lineId,
		held: liveId == null ? echo?.held ?? false : receipt.held,
		...(receipt.history == null ? {} : { history: receipt.history }),
	};
	if (echo == null || echo.id === id || (receipt.history == null && !echo.mine)) {
		updateItem(projection, key, id, named);
		return;
	}
	foldLine(projection, key, original, { ...echo, ...named, id, at: original.at, mine: original.mine }, echo);
}

/** A send's receipt is gone without a commit. Its outcome stays unknown, so
 * the bubble says it was not confirmed, and keeps the receipt's name to match
 * the room's copy by. One the session says never left has failed for the
 * reason `notSent` gives, unless an earlier send of the line is still in
 * doubt. */
export function releaseSentLine(projection: PageProjection, operation: string, notSent?: string): void {
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat" || item.operation !== operation) continue;
			const failed = notSent != null && item.correlation == null;
			updateItem(projection, key, item.id, {
				state: failed ? "failed" : "unconfirmed",
				sendFailure: failed ? notSent : item.sendFailure,
				awaitingReceipt: undefined,
				correlation: item.correlation ?? (failed ? undefined : item.operation),
				operation: undefined,
				retryable: false,
			});
		}
	}
}
