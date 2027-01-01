// Which of the page's directory connections it has had, and which it has now.
// The mycelium fades from this, and the page checks its build from it.

import type { DirId } from "../../rust/directory_id.ts";
import type { RoomsStore } from "../store.ts";
import { type DirView, saidSession } from "./directory.ts";

/** The page's connections after one change to its directories. A directory
 * counts once it has been seen connected, because the arrival already grew the
 * network for its first connection and a first dial that fails lost nothing.
 * A directory the page forgets stops counting. */
interface Connections {
	/** All directories held, including those whose first connection is pending. */
	readonly total: number;
	/** Directories this page has seen connected and still holds. */
	readonly seen: number;
	/** How many of those are connected now. */
	readonly connected: number;
	/** How many the page says are connected, which a short drop leaves alone. */
	readonly said: number;
}

/** Call `onChange` with the page's connections now, then after every change to
 * its directories. Returns the unsubscribe. */
export function watchConnections(store: RoomsStore, onChange: (connections: Connections) => void): () => void {
	const seen = new Set<DirId>();
	let dirs: ReadonlyMap<DirId, DirView> | null = null;
	const look = () => {
		const next = store.get().dirs;
		if (next === dirs) return;
		dirs = next;
		for (const id of seen) if (!next.has(id)) seen.delete(id);
		let connected = 0;
		let said = 0;
		for (const [id, dir] of next) {
			if (dir.session === "connected") {
				seen.add(id);
				connected += 1;
			}
			if (seen.has(id) && saidSession(dir) === "connected") said += 1;
		}
		onChange({ total: next.size, seen: seen.size, connected, said });
	};
	look();
	return store.subscribe(look);
}
