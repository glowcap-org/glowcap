// A refusal whose control has gone: the card closed or the row left while its
// act was still running. Nothing on the page can say it any more, so it is
// raised as a notice that names what it was about.
import { useEffect, useRef } from "react";
import { useRoomsProjection } from "./hooks.ts";
import { toast } from "./store/chrome.ts";

/** What `useAsyncAction` calls once its control has gone. */
export function useLateRefusal(say: (why: string) => string): (why: string) => void {
	const projection = useRoomsProjection();
	return (why) => toast(projection, "failure", say(why));
}

/** The same for a surface that shows its own refusals. Call it with each
 * answer: it raises a refusal only once the surface has gone, or while
 * `shown` is false for one drawn on a card that closes around it. */
export function useSayLate(shown = true): (why: string, say: (why: string) => string) => void {
	const projection = useRoomsProjection();
	const drawn = useRef(true);
	useEffect(() => {
		drawn.current = shown;
		return () => {
			drawn.current = false;
		};
	}, [shown]);
	return (why, say) => {
		if (why !== "" && !drawn.current) toast(projection, "failure", say(why));
	};
}
