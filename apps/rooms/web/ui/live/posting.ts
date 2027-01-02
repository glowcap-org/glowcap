// Whether a view of an agent's turn or session can post into the conversation
// it stands in. A view drawn outside the page has none to post into.
import { useContext, useSyncExternalStore } from "react";
import { noSubscription } from "../state/subscription.ts";
import { RoomsStoreContext } from "../state/use_state.ts";
import { mayWrite } from "../state/chat/writing.ts";

/** Whether this workspace can post a line into the named conversation. */
export function useConversationPosting(key: string | undefined): boolean {
	const page = useContext(RoomsStoreContext);
	const read = () => {
		if (page == null || key == null) return false;
		const state = page.get();
		const conv = state.convs.get(key);
		return conv != null && mayWrite(state, conv);
	};
	return useSyncExternalStore(page?.api.subscribe ?? noSubscription, read, read);
}
