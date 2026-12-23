// The code that draws an opened view's record, which loads apart from the card
// it fills. Loaded once, it is here for every card after.
import { useEffect, useState } from "react";
import type { TurnPlace } from "../../../lib/live/thread.ts";
import { loadLiveOpened } from "../chunks.ts";
import type { Opened } from "../session/managed/following.ts";
import type { PublishedSelection } from "./transcript/PublishedWithin.tsx";

/** What was opened over a view: an object its record links, or the session its conversation publishes. */
export type BeneathView =
	| { opened: Opened; turn?: TurnPlace | null; publicTurn?: string }
	| { publication: PublishedSelection };

type OpenedModule = Awaited<ReturnType<typeof loadLiveOpened>>;

let loaded: OpenedModule | null = null;

export async function loadOpened(): Promise<OpenedModule> {
	return loaded ??= await loadLiveOpened();
}

/** The code once it is here, null while it is on its way, and "lost" when the
 * download failed. A browser keeps a failed module, so only a reload asks for it again. */
export function useOpenedModule(): OpenedModule | "lost" | null {
	const [module, setModule] = useState<OpenedModule | "lost" | null>(loaded);
	useEffect(() => {
		if (module != null) return;
		let wanted = true;
		const settle = (next: OpenedModule | "lost") => {
			if (wanted) setModule(next);
		};
		// tolerant: the card says the record did not load and offers the reload that can.
		loadOpened().then(settle, () => settle("lost"));
		return () => {
			wanted = false;
		};
	}, [module]);
	return module;
}
