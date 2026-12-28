// The operations half of a managed session over a link a test controls.
import { snapshot } from "./managed_viewer.ts";
import { type ActionPieces, closed, oneLinkDoor, ownerEntry, unread } from "./managed_link.ts";
import "./match_media.ts";
import { ManagedReads } from "../../web/ui/session/managed/reads.ts";
import { LocalRefusal } from "../../lib/text/failure.ts";
import { fakeHandle } from "./managed_link.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import type { OperationsSession } from "../../web/ui/session/managed/operations.ts";
import type { WorkspaceSnapshot } from "../../web/ui/session/managed/model.ts";

export const { RoomsPage } = await import("../../web/ui/page.ts");
export const { managedOperations } = await import("../../web/ui/session/managed/operations.ts");

/** An operations session whose link is lost for every read that does not
 * wait, and whose waiting reads end as a first send does once the bound
 * passes. */
export function lossyOperations(
	held: WorkspaceSnapshot["intent"]["operations"],
	more: Partial<OperationsSession> & Omit<ActionPieces, "actions"> & { lost?: Error } = {},
) {
	const current = snapshot();
	current.intent.operations = held;
	const { lost: given, execute, command, completeResult, readNow, candidateNow, notices, ...rest } = more;
	const lost = given ?? closed();
	const sent: string[] = [];
	const actions = rest.actions ?? {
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
		reads: new ManagedReads(),
		current,
		candidateBeforeSending: () => Promise.reject(new LocalRefusal("not-sent")),
		completeOperation: unread("completeOperation"),
		readBeforeSending: () => Promise.reject(new LocalRefusal("not-sent")),
		request: () => Promise.reject(new LocalRefusal("not-sent")),
		requestNow,
		linkTells: (error) => error === lost,
		onRelink: () => () => {},
		subscribe: unread("subscribe"),
		...ownerEntry({
			current,
			requestNow,
			actions: fakeHandle<ManagedRoomsSession["actions"]>(actions),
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
		actions,
	};
	return { session, sent, current };
}
