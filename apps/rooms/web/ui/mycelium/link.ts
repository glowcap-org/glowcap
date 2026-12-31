// Holds the mycelium under the page and dims it while the page is offline.
// ground.js holds the mycelium here and page.js binds it to the connections,
// so the mycelium's code stays out of page.js.

import type { PageProjection } from "../store/projection.ts";
import { watchConnections } from "../server/connection_watch.ts";

/** What the page needs of `Mycelium` (live.ts). Both calls are idempotent:
 * the mycelium owns whether it is dimmed. */
interface Ground {
	dim(): void;
	regrow(): void;
}

// The mycelium starts once the page's GPU device answers, so a request can
// arrive first. Each one waits on the same promise, so they land in order.
let held: Promise<Ground | null> = Promise.resolve(null);

/** Hold the page's mycelium as it starts. It resolves to null if the browser
 * could not draw one. */
export function holdGround(mycelium: Promise<Ground | null>): void {
	held = mycelium;
}

const heldGround: Ground = {
	dim: () => void held.then((ground) => ground?.dim()),
	regrow: () => void held.then((ground) => ground?.regrow()),
};

/** Dim `ground` while the page says every directory it has seen connected is out
 * of reach, and regrow it when one connects. Returns the unsubscribe. */
export function bindGroundToConnections(projection: PageProjection, ground: Ground = heldGround): () => void {
	return watchConnections(projection, ({ seen, said }) => {
		if (seen > 0 && said === 0) ground.dim();
		else ground.regrow();
	});
}
