// A refusal whose control has gone: the card closed or the row left while its
// act was still running. Nothing on the page can say it any more, so it is
// raised as a notice that names what it was about.
import { useRoomsProjection } from "./hooks.ts";
import { toast } from "./store/chrome.ts";

/** What `useAsyncAction` calls once its control has gone. */
export function useLateRefusal(say: (why: string) => string): (why: string) => void {
	const projection = useRoomsProjection();
	return (why) => toast(projection, "failure", say(why));
}
