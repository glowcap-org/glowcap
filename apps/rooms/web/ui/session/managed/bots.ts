// The bots this person operates, kept by the workspace (ADR-0078): saving a
// pasted operator link and forgetting one, each one acquisition.
import { commitRereading } from "./acquisition.ts";
import type { ManagedRoomsSession } from "./session.ts";

type Requests = Pick<ManagedRoomsSession, "request">;

/** Keep `link`, a bot's operator link, under its own row. Saving reaches the
 * bot's session once, so a link nothing answers is refused unsaved, and a
 * link the workspace already keeps commits nothing. */
export function saveBot(session: Requests, link: string): Promise<void> {
	return commitRereading(() => session.request((workspace) => workspace.prepareSaveBot(link)));
}

/** Let go of the bot row `id` and the link it holds. */
export function forgetBot(session: Requests, id: string): Promise<void> {
	return commitRereading(() => session.request((workspace) => workspace.prepareForgetBot(id)));
}
