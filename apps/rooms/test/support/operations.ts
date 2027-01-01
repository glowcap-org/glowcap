// The operations half of a managed session over a link a test controls.
import { snapshot } from "./viewer.ts";
import { type ActionPieces, closed, oneLinkDoor, ownerEntry, unread } from "./attached_link.ts";
import "./match_media.ts";
import { SessionReads } from "../../web/ui/session/link/reads.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { fakeHandle } from "./attached_link.ts";
import type { RoomsSession } from "../../web/ui/session/session.ts";
import type { OperationsSession } from "../../web/ui/session/operations/operations.ts";
import type { WorkspaceSnapshot } from "../../web/ui/session/model.ts";

export const { RoomsTab } = await import("../../web/ui/session/tab.ts");
export const { operationsActs } = await import("../../web/ui/session/operations/operations.ts");

/** An operations session whose link is lost for every read that does not
 * wait, and whose waiting reads end as a first send does once the bound
 * passes. */
export function lossyOperations(
	held: WorkspaceSnapshot["intent"]["operations"],
	more: Partial<OperationsSession> & Omit<ActionPieces, "requests"> & { lost?: Error } = {},
) {
	const current = snapshot();
	current.intent.operations = held;
	const { lost: given, execute, command, completeResult, readNow, candidateNow, notices, ...rest } = more;
	const lost = given ?? closed();
	const sent: string[] = [];
	const requests = rest.requests ?? {
		operations: unread("operations"),
		replace: unread("replace"),
		run: (name: string) => {
			sent.push(name);
			return Promise.resolve(null);
		},
	};
	const requestNow = rest.requestNow ?? (() => Promise.reject(lost));
	const session: OperationsSession = {
		...oneLinkDoor({}),
		reads: new SessionReads(),
		current,
		candidateBeforeSending: () => Promise.reject(new LocalRefusal("not-sent")),
		readBeforeSending: () => Promise.reject(new LocalRefusal("not-sent")),
		request: () => Promise.reject(new LocalRefusal("not-sent")),
		requestNow,
		linkTells: (error) => error === lost,
		onRelink: () => () => {},
		subscribe: unread("subscribe"),
		...ownerEntry({
			current,
			requestNow,
			requests: fakeHandle<RoomsSession["requests"]>(requests),
			execute: execute ?? (async (_id, send, complete) => {
				await complete(await send());
			}),
			command: command ?? (() => Promise.resolve({ id: "op" } as never)),
			completeResult: completeResult ?? (() => Promise.resolve()),
			readNow,
			candidateNow,
			notices,
		}),
		...rest,
		requests,
	};
	return { session, sent, current };
}
