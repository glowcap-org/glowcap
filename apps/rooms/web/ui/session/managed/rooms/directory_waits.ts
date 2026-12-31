// Waiting for a directory this session has just been pointed at: for the name
// its reader asked for, or, under no name, for its first answer.
import type { DirId } from "../../../rooms/directory.ts";
import type { PageProjection } from "../../../store/projection.ts";
import * as store from "../../../store.ts";
import type { ManagedRoomsSession } from "../session.ts";
import { LocalRefusal } from "../../../../../lib/text/failure.ts";
import { directoryById } from "../conversation_lookup.ts";

/** Wait for the registration of directory `id` once its row is committed. The
 * row is the one the commit left in the session, so no read waits for a link. */
export async function registeredAfter(
	after: Pick<ManagedRoomsSession, "current" | "directoryRegistered">,
	id: DirId,
	signal: AbortSignal | undefined,
): Promise<void> {
	const selected = directoryById(after.current, id);
	if (signal?.aborted) return;
	if (selected == null) throw new LocalRefusal("directory-gone");
	await after.directoryRegistered(selected, signal);
}

/** Wait for directory `id`, which knows its reader by no name, to answer with
 * its rooms. One that was out of reach is dialed again. */
export async function directoryAnswered(
	projection: PageProjection,
	session: ManagedRoomsSession,
	id: DirId,
	signal: AbortSignal | undefined,
): Promise<void> {
	const connection = () => projection.get().dirs.get(id)?.session;
	if (connection() === "disconnected") {
		store.patchDir(projection, id, { session: "connecting", statusText: "" });
		await session.actions.retryMembership(id);
	}
	// The session reports a dial that fails, which `membershipStatus` writes.
	await new Promise<void>((resolve) => {
		const settle = () => {
			const now = connection();
			if (signal?.aborted !== true && now != null && now !== "connected" && now !== "disconnected") return;
			stop();
			signal?.removeEventListener("abort", settle);
			resolve();
		};
		const stop = projection.subscribe(settle);
		signal?.addEventListener("abort", settle);
		settle();
	});
	if (signal?.aborted) return;
	if (connection() == null) throw new LocalRefusal("directory-gone");
	if (connection() === "disconnected") throw new LocalRefusal("directory-unreached");
}
