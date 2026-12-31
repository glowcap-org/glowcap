// Delivery is permanent evidence. A numeric line name is usable only while
// the exact field acquired from that receipt remains in the same membership.
import { conversationById } from "../conversation_lookup.ts";
import * as z from "zod/mini";
import type { Committed } from "../changes/committed.ts";
import { type ManagedOperation, ResultAcquisitionError, ResultExpired } from "../changes/operation.ts";
import type { ManagedRoomsSession } from "../session.ts";
import { conversationIdentity, HistoryCoordinateSchema, type WorkspaceSnapshot } from "../model.ts";

/** The schema is the one definition of a command's line receipt: the type
 * and the validator both derive from it. A receipt may omit fields. It may
 * not lie about them. */
const LineResultSchema = z.object({
	id: z.optional(z.nullable(z.number())),
	line: z.optional(z.nullable(z.string())),
	history: z.optional(z.nullable(HistoryCoordinateSchema)),
});
export type LineResult = z.infer<typeof LineResultSchema>;

/** Whether a command receipt has the line-result shape. */
export function isLineResult(raw: unknown): raw is LineResult {
	return z.safeParse(LineResultSchema, raw).success;
}
export interface LineAdoption {
	conversation: string;
	identity: string;
	inbox?: string;
	handle: string;
}

export class CompletedLine {
	constructor(readonly result: LineResult | null, readonly adoption?: LineAdoption) {}
	/** Read immediately before presentation, with no asynchronous work between. */
	receipt(snapshot: WorkspaceSnapshot | null) {
		const row = conversationById(snapshot, this.adoption?.conversation);
		const live = row != null && this.adoption != null &&
			conversationIdentity(row) === this.adoption.identity && row.inbox === this.adoption.inbox &&
			(row.kind === "room" ? row.seat != null : !row.closed) &&
			row.lines?.some((line) => line.id === this.result?.id && line.handle === this.adoption!.handle) === true;
		return { id: live ? this.result?.id ?? undefined : undefined, history: this.result?.history, held: live };
	}
}

/** The partial result a failed acquisition carried, read as the line result
 * the committed send produced. An unprovable shape claims no receipt. */
export function degradedCompletion(error: ResultAcquisitionError): CompletedLine {
	const result: unknown = error.result;
	return new CompletedLine(isLineResult(result) ? result : null);
}

/** Acquire the line a committed `command` made in `conversation` and `confirm`
 * it. Delivery is known by then, so the line is confirmed whatever its result
 * meets. A result that failed keeps its operation for recovery and is thrown.
 * One that expired with an earlier session has nothing left to recover. */
export async function confirmLine(
	session: ManagedRoomsSession,
	conversation: string,
	command: ManagedOperation,
	after: Committed,
	confirm: (completed?: CompletedLine) => void,
): Promise<void> {
	let completed: CompletedLine | undefined;
	try {
		completed = await session.actions.acquireLine(conversation, command, after);
	} catch (error) {
		if (error instanceof ResultAcquisitionError) confirm(degradedCompletion(error));
		if (!(error instanceof ResultExpired)) throw error;
		session.finish(command);
	}
	confirm(completed);
}
