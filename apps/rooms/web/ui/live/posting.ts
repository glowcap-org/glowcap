// Whether a view of an agent's turn or session can post into the conversation
// it stands in. A view drawn outside the page has none to post into.
import { useContext, useSyncExternalStore } from "react";
import { RoomsProjectionContext } from "../hooks.ts";

function noWorkspaceSubscription(): () => void {
	return () => {};
}

/** Whether this workspace can post a line into the named conversation. */
export function useConversationPosting(key: string | undefined): boolean {
	const page = useContext(RoomsProjectionContext);
	const read = () => {
		if (page == null || key == null) return false;
		const { convs, managedAccess } = page.get();
		if (
			managedAccess.status !== "active" ||
			managedAccess.effective?.permissions.includes("interactWorkspace") !== true
		) {
			return false;
		}
		const conv = convs.get(key);
		return conv?.type === "room"
			? conv.membership === "joined" && conv.membershipKind === "participant"
			: conv?.type === "dm" && conv.line === "live";
	};
	return useSyncExternalStore(page?.api.subscribe ?? noWorkspaceSubscription, read, read);
}
