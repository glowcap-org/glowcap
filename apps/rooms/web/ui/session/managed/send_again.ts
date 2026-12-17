// Send a message whose answer was lost again, under the name of its first
// send. The room answers a name it holds with the line that send made, so
// pressing this while the first send did land adds no second line.
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { isSessionConv } from "../../conversation.ts";
import { ResultAcquisitionError, ResultExpired } from "./operation.ts";
import { CompletedLine, isLineResult } from "./completed_line.ts";

/** The words a room message was sent with and the name its first send gave
 * the room. A line keeps them for as long as it can be sent again. */
export interface SendAgain {
	readonly name: string;
	readonly args: readonly string[];
}

/** The `say` that sends `again` once more: each part the command carries in
 * its own place, empty where the line carried none, and the name last. */
export function sayAgain(again: SendAgain): string[] {
	const [conversation, text, previews = "[]", links = "", act = "", place = ""] = again.args;
	return [conversation, text, previews, links, act, place, again.name];
}

/** Whether `item` offers to be sent again: a room message shown as not
 * confirmed whose first receipt the session no longer holds. While the
 * session holds that receipt, the change is picked back up or let go first. */
export function sendsAgain(item: { state?: string; again?: SendAgain; operation?: string }): boolean {
	return item.state === "unconfirmed" && item.again != null && item.operation == null;
}

/** Send line `id` of `key` again if it is one that can be. The line shows as
 * sending until the room answers, and goes back to not confirmed when the
 * answer is lost again. Says whether the line was one to send again. */
export function sendAgain(
	page: RoomsPageContext,
	session: ManagedRoomsSession,
	key: string,
	id: number,
	failures: (error: unknown) => void,
): boolean {
	const projection = page.projection;
	const row = store.getConv(projection, key);
	const item = store.historyOf(projection, key).find((line) => line.id === id);
	if (item?.kind !== "chat" || !sendsAgain(item)) return false;
	if (row == null || !isSessionConv(row) || item.again == null) return false;
	const again = item.again;
	const operation = crypto.randomUUID();
	// The room's copy of the line carries the first send's name, so the line
	// keeps that name to be matched by.
	store.updateItem(projection, key, id, {
		state: "sending",
		awaitingReceipt: true,
		operation,
		correlation: again.name,
	});
	const confirm = (completed?: CompletedLine) =>
		store.confirmSentLine(projection, key, id, completed?.receipt(session.current) ?? { held: false });
	void session.execute(
		operation,
		() => session.command("say", sayAgain(again), operation),
		async (command, after) => {
			confirm(await session.actions.acquireLine(row.persistId, command, after));
		},
	).catch((error: unknown) => {
		if (error instanceof ResultAcquisitionError) {
			const result: unknown = error.result;
			confirm(new CompletedLine(isLineResult(result) ? result : null));
		} else if (error instanceof ResultExpired) {
			confirm();
		} else {
			store.updateItem(projection, key, id, {
				state: "unconfirmed",
				awaitingReceipt: undefined,
				operation: undefined,
			});
		}
		failures(error);
	});
	return true;
}
