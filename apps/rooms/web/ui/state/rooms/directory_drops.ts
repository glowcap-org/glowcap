// When a directory's connection has been out for long enough to say so. The
// page decides it once for each directory, and everything that describes a
// connection reads the answer (`saidSession`).

import { CONNECTION_DROP_MS } from "./directory.ts";
import type { DirId } from "../../rust/directory_id.ts";
import { realTimers } from "../../../../lib/after_clock.ts";
import { patchDir } from "./dirs.ts";
import { forgetRosters } from "./rooms.ts";
import type { RoomsStore } from "../store.ts";

/** Marks each directory overdue once it has gone `CONNECTION_DROP_MS`
 * without connecting, however often it is dialed meanwhile, and lets go of who
 * was in the rooms it took. One that connects has as long to grant the
 * reader's name again before the page stops saying it. Returns the
 * unsubscribe. */
export function watchDrops(store: RoomsStore, clock = realTimers): () => void {
	/** What each wait is for: a drop to end, or a connected directory to grant
	 * the name. */
	const waits = new Map<DirId, { readonly connected: boolean; readonly cancel: () => void }>();
	const settle = (id: DirId) => {
		waits.get(id)?.cancel();
		waits.delete(id);
	};
	const look = () => {
		const { dirs } = store.get();
		for (const id of waits.keys()) if (!dirs.has(id)) settle(id);
		for (const [id, dir] of dirs) {
			const connected = dir.session === "connected";
			if (waits.has(id) && waits.get(id)?.connected !== connected) settle(id);
			if (connected && dir.saidNick === dir.nick) settle(id);
			else if (!dir.overdue && !waits.has(id)) {
				waits.set(id, {
					connected,
					cancel: clock.after(CONNECTION_DROP_MS, () => {
						waits.delete(id);
						if (connected) {
							patchDir(store, id, { saidNick: "" });
							return;
						}
						patchDir(store, id, { overdue: true });
						const out = [...store.get().convs.values()].filter((conv) =>
							conv.type === "room" && conv.dir === id && conv.membership.state !== "joined"
						);
						forgetRosters(store, out.map((conv) => conv.key));
					}),
				});
			}
		}
	};
	look();
	const stop = store.subscribe(look);
	return () => {
		stop();
		for (const id of waits.keys()) settle(id);
	};
}
