// The bots this person operates, kept by the workspace (ADR-0078): saving a
// pasted operator link and forgetting one, each one acquisition.
import { commitRereading } from "./changes/acquisition.ts";
import type { ManagedRoomsSession } from "./session.ts";

type Requests = Pick<ManagedRoomsSession, "request">;

/** The session could not confirm a live bot at the pasted link. */
export class BotLinkFailure extends Error {
	constructor(readonly stopped: string) {
		super(stopped);
	}
}

/** Check the operator link once. A conflict changes the workspace revision,
 * so only the acquisition needs to be prepared again. */
export async function saveBot(session: Requests, link: string): Promise<void> {
	const stopped = await session.request((workspace) => workspace.checkBotLink(link));
	if (stopped !== null) throw new BotLinkFailure(stopped);
	await commitRereading(() => session.request((workspace) => workspace.prepareSaveBot(link)));
}

/** Let go of the bot row `id` and the link it holds. */
export function forgetBot(session: Requests, id: string): Promise<void> {
	return commitRereading(() => session.request((workspace) => workspace.prepareForgetBot(id)));
}
