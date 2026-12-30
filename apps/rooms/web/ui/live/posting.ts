// Whether a view of an agent's turn or session can post into the conversation
// it stands in. A view drawn outside the page has none to post into.
import { useContext, useSyncExternalStore } from "react";
import { noSubscription, RoomsProjectionContext } from "../hooks.ts";
import { roomPlace } from "../store/rooms.ts";

/** Whether this workspace can post a line into the named conversation. */
export function useConversationPosting(key: string | undefined): boolean {
	const page = useContext(RoomsProjectionContext);
	const read = () => {
		if (page == null || key == null) return false;
		const state = page.get();
		const { convs, managedAccess } = state;
		if (
			managedAccess.status !== "active" ||
			managedAccess.effective?.permissions.includes("interactWorkspace") !== true
		) {
			return false;
		}
		const conv = convs.get(key);
		return conv?.type === "room"
			? roomPlace(state, conv) === "posts"
			: conv?.type === "dm" && conv.line.state === "live";
	};
	return useSyncExternalStore(page?.api.subscribe ?? noSubscription, read, read);
}
