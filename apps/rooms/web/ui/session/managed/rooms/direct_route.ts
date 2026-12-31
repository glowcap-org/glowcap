// One observer owns its reads for as long as this reciprocal inbox is current.
import { conversationById } from "../conversation_lookup.ts";
import type { ConversationIntent } from "../model.ts";
import { privateReadKey } from "../link/reads.ts";
import type { ManagedRoomsSession } from "../session.ts";

export interface DirectRoute {
	readonly author: string;
	readonly access: string;
	readonly inbox: string;
	readonly source: string;
	readonly generation: number;
	readonly recovery: symbol | null;
}

/** Preserve identity across unrelated workspace updates. Once withdrawn, a
 * grant cannot pick up an earlier read or retry, even at identical coordinates. */
function directRoute(
	prior: DirectRoute | null,
	row: ConversationIntent | undefined,
	generation: number,
	interact: boolean,
): DirectRoute | null {
	if (row?.kind !== "direct" || row.closed) return null;
	const { access, inbox, source } = row;
	if (access == null || inbox == null || source == null) return null;
	if (
		prior?.generation === generation && prior.access === access && prior.inbox === inbox &&
		prior.source === source && (prior.recovery != null) === interact
	) return prior;
	return {
		author: JSON.stringify([access, inbox, source]),
		access,
		inbox,
		source,
		generation,
		recovery: interact ? privateReadKey("direct-continuation") : null,
	};
}

type RouteSession = Pick<ManagedRoomsSession, "current" | "permits"> & {
	readonly link: { readonly live: boolean; readonly generation: number } | null;
};

export function observeDirectRoute(session: RouteSession | null, conversation: string | undefined) {
	let current: DirectRoute | null = null;
	return () => {
		const link = session?.link;
		if (session == null || link?.live === false || !session.permits("observeWorkspace")) {
			current = null;
		} else {
			current = directRoute(
				current,
				conversationById(session.current, conversation),
				link?.generation ?? 0,
				session.permits("interactWorkspace"),
			);
		}
		return current;
	};
}
