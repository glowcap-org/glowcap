// What a saved directory row says of the connection this page shows for it.
import { managedSessionText as managedText } from "../../../../../lib/text/managed_session.ts";
import type { DirView } from "../../../rooms/directory.ts";
import type { DirectoryIntent } from "../model.ts";

interface DirectoryConnectionPatch {
	readonly session?: "connected" | "reconnecting";
	readonly statusText?: string;
}

export function resolveDirectoryConnectionStatus(
	row: DirectoryIntent,
	held: DirView,
): DirectoryConnectionPatch {
	// Registration retirement is a live fact, even when cleanup succeeds.
	// A directory with no nickname can still be observed independently.
	const lostRegistration = row.nick !== "" && row.nick === held.requestedNick &&
		row.name == null && held.nick !== "";
	const registrationArrived = row.name != null && row.assignedNick != null && held.nick !== row.assignedNick;
	if (registrationArrived) {
		return { session: "connected", statusText: "" };
	}
	if (lostRegistration) {
		return { session: "reconnecting", statusText: managedText.directoryUnavailable };
	}
	return {};
}
