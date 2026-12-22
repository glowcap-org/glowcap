// Send a message whose answer was lost again, under the name of its first
// send. The room answers a name it holds with the line that send made, so
// pressing this while the first send did land adds no second line.
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { SessionConv } from "../../conversation.ts";
import type { PageProjection } from "../../store/projection.ts";
import { ResultAcquisitionError, ResultExpired } from "./operation.ts";
import { type CompletedLine, degradedCompletion } from "./completed_line.ts";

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

/** Confirm a line whose send reported a failure that says it was delivered.
 * Says whether it did. */
export function delivered(error: unknown, confirm: (completed?: CompletedLine) => void): boolean {
	if (error instanceof ResultAcquisitionError) confirm(degradedCompletion(error));
	else if (error instanceof ResultExpired) confirm();
	else return false;
	return true;
}

/** Settle line `id` as sent when the room's own copy already named it, whatever
 * its send met. `held` is the change whose receipt the session still holds.
 * Says whether it had. */
export function landed(projection: PageProjection, key: string, id: number, held: string | undefined): boolean {
	const line = store.historyOf(projection, key).find((line) => line.id === id);
	if (line?.kind !== "chat" || (line.lineId == null && line.history == null)) return false;
	store.updateItem(projection, key, id, {
		state: undefined,
		awaitingReceipt: undefined,
		retryable: held != null,
		operation: held,
		unsent: undefined,
	});
	return true;
}

/** Send a line of `row` that can be (`sendsAgain`) again. The line shows as
 * sending until the room answers, and goes back to not confirmed when the
 * answer is lost again. */
export async function sendAgain(
	{ projection }: RoomsPageContext,
	session: ManagedRoomsSession,
	row: SessionConv,
	{ id, again }: { readonly id: number; readonly again: SendAgain },
): Promise<void> {
	const { key } = row;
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
	try {
		await session.execute(
			operation,
			() => session.command("say", sayAgain(again), operation),
			async (command, after) => {
				confirm(await session.actions.acquireLine(row.persistId, command, after));
			},
		);
	} catch (error) {
		// A receipt the session still holds settles the line.
		const held = session.pending.includes(operation) ? operation : undefined;
		if (!delivered(error, confirm) && !landed(projection, key, id, held)) {
			store.updateItem(projection, key, id, {
				state: "unconfirmed",
				awaitingReceipt: undefined,
				operation: held,
				retryable: held != null,
			});
		}
		throw error;
	}
}
