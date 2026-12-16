// A line this reader sent, named by its commit receipt and settled by result
// acquisition, with the room's echo of it folded into the one bubble.

import type { ChatItem, HistoryCoordinate } from "../conversation.ts";
import type { PageProjection } from "./projection.ts";
import { foldLine, historyOf, lineByCoordinate, lineByLineId, updateItem } from "./items.ts";

/** The room's names for a committed send. */
interface SentLineReceipt {
	id?: number;
	history?: HistoryCoordinate | null;
}

/** Whether the room's own copy of this reader's change already shows on
 * `item`, which proves the change went through. A send's copy folds into its
 * bubble and names it. The copy of `edit` shows the words it wrote: a room
 * names the change a line answers only on a post (`postCorrelated`), so its
 * copy of an edit carries no change id, and the words are what match it. */
export function copyShown(
	item: Pick<ChatItem, "lineId" | "history" | "text">,
	edit?: { readonly text: string },
): boolean {
	return edit == null ? item.lineId != null || item.history != null : item.text === edit.text;
}

/** Whether the room's copy of the change `operation` reached the page, which
 * says it went through. */
export function holdsCopy(projection: PageProjection, operation: string): boolean {
	return projection.holdsCopy(operation);
}

/** `item`'s copies with the change `operation`, when a line of the room's
 * carrying it arrives as `item` in the conversation `key`, which the page
 * notes as that change's copy. */
export function withCopy(
	projection: PageProjection,
	key: string,
	item: Pick<ChatItem, "copies"> | undefined,
	operation: string | undefined,
): Pick<ChatItem, "copies"> {
	if (operation == null) return {};
	projection.noteCopy(key, operation);
	const copies = item?.copies ?? [];
	return copies.includes(operation) ? {} : { copies: [...copies, operation] };
}

/** Confirm the send bubble `item` once the room's copy folded into it, and
 * say whether it did. */
export function confirmShown(projection: PageProjection, key: string, item: ChatItem): boolean {
	if (!copyShown(item)) return false;
	updateItem(projection, key, item.id, confirmedFields(item));
	return true;
}

/** What a confirmed send keeps of `item`: its receipt is consumed, and the
 * names it already has stay. */
function confirmedFields(item: Pick<ChatItem, "correlation" | "operation">) {
	return {
		state: undefined,
		awaitingReceipt: undefined,
		correlation: item.correlation ?? item.operation,
		operation: undefined,
		retryable: undefined,
	};
}

/** Commit observation proves delivery before returned names or controls can be
 * read. Consume the operation association without inventing either identity. */
export function confirmSentOperations(projection: PageProjection, operations: ReadonlySet<string>): void {
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat" || item.operation == null || !operations.has(item.operation)) continue;
			updateItem(projection, key, item.id, confirmedFields(item));
		}
	}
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

/** The page let a send's receipt go without its outcome. A bubble the room's
 * copy already folded into arrived, so it is confirmed. A send that never
 * went out failed. Any other stays unknown, so it says it was not confirmed
 * and offers no retry, and it keeps the operation as its correlation, so a
 * copy that arrives later folds into it and confirms it. Says whether a
 * bubble showed the send. */
export function releaseSentLine(projection: PageProjection, operation: string, sent = true): boolean {
	let shown = false;
	for (const [key, history] of projection.get().histories) {
		for (const item of history) {
			if (item.kind !== "chat" || item.operation !== operation) continue;
			shown = true;
			if (confirmShown(projection, key, item)) continue;
			updateItem(projection, key, item.id, {
				state: sent ? "unconfirmed" : "failed",
				awaitingReceipt: undefined,
				operation: undefined,
				correlation: sent ? item.correlation ?? operation : undefined,
				retryable: false,
			});
		}
	}
	return shown;
}
