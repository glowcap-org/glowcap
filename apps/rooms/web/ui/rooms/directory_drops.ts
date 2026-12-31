// When a directory's connection has been out for long enough to say so. The
// page decides it once for each directory, and everything that describes a
// connection reads the answer (`saidSession`).

import type { DirId } from "./directory.ts";
import { clock, PRESENTATION } from "../behavior/presentation.ts";
import { patchDir } from "../store/dirs.ts";
import { forgetRosters } from "../store/rooms.ts";
import type { PageProjection } from "../store/projection.ts";

/** Marks each directory overdue once it has gone `PRESENTATION.connection`
 * without connecting, however often it is dialed meanwhile, and lets go of who
 * was in the rooms it took. One that connects has as long to grant the
 * reader's name again before the page stops saying it. Returns the
 * unsubscribe. */
export function watchDrops(projection: PageProjection, later = clock.later): () => void {
	/** What each wait is for: a drop to end, or a connected directory to grant
	 * the name. */
	const waits = new Map<DirId, { readonly connected: boolean; readonly cancel: () => void }>();
	const settle = (id: DirId) => {
		waits.get(id)?.cancel();
		waits.delete(id);
	};
	const look = () => {
		const { dirs } = projection.get();
		for (const id of waits.keys()) if (!dirs.has(id)) settle(id);
		for (const [id, dir] of dirs) {
			const connected = dir.session === "connected";
			if (waits.has(id) && waits.get(id)?.connected !== connected) settle(id);
			if (connected && dir.saidNick === dir.nick) settle(id);
			else if (!dir.overdue && !waits.has(id)) {
				waits.set(id, {
					connected,
					cancel: later(() => {
						waits.delete(id);
						if (connected) {
							patchDir(projection, id, { saidNick: "" });
							return;
						}
						patchDir(projection, id, { overdue: true });
						const out = [...projection.get().convs.values()].filter((conv) =>
							conv.type === "room" && conv.dir === id && conv.membership.state !== "joined"
						);
						forgetRosters(projection, out.map((conv) => conv.key));
					}, PRESENTATION.connection),
				});
			}
		}
	};
	look();
	const stop = projection.subscribe(look);
	return () => {
		stop();
		for (const id of waits.keys()) settle(id);
	};
}
