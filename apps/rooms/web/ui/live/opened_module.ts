// The code that draws an opened view's record, which loads apart from the card
// it fills.
import { useEffect, useState } from "react";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import { loadLiveOpened } from "../page/chunks.ts";
import type { Opened } from "../session/managed/following.ts";
import type { PublishedSelection } from "./transcript/PublishedWithin.tsx";

/** What was opened over a view: an object its record links, or the session its conversation publishes. */
export type BeneathView =
	| { opened: Opened; turn?: TurnPlace | null; publicTurn?: string }
	| { publication: PublishedSelection };

type OpenedModule = Awaited<ReturnType<typeof loadLiveOpened>>;

/** The code once it is here, null while it is on its way, and "lost" when the
 * download failed. Its card offers the reload, which asks again in every browser. */
export function useOpenedModule(): OpenedModule | "lost" | null {
	const [module, setModule] = useState<OpenedModule | "lost" | null>(() => loadLiveOpened.landed() ?? null);
	useEffect(() => {
		if (module != null) return;
		let wanted = true;
		const settle = (next: OpenedModule | "lost") => {
			if (wanted) setModule(next);
		};
		// tolerant: the card says the record did not load and offers the reload that can.
		loadLiveOpened().then(settle, () => {
			loadLiveOpened.forget();
			settle("lost");
		});
		return () => {
			wanted = false;
		};
	}, [module]);
	return module;
}
