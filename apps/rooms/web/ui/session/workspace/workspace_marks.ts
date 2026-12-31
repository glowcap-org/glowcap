// Listing and deleting the workspaces this browser saved, by the
// marks it keeps about each. `workspace_choice.ts` owns the marks of the one
// workspace a tab opens.
import type { LocalRefusal } from "../../../../lib/text/failure.ts";
import { localArea, sessionArea } from "../../browser/storage.ts";
import { DELETING, PREFIX, RESUME, STARTING, TAB, validId } from "./workspace_choice.ts";

/** Startup and deletion marks keep private storage reachable even if the
 * corresponding Store was never created or was already erased. */
export function workspaceMarks() {
	const saved = new Set<string>();
	const starting = new Set<string>();
	const deleting = new Set<string>();
	for (const key of localArea.keys()) {
		const prefix = key.startsWith(PREFIX)
			? PREFIX
			: key.startsWith(STARTING)
			? STARTING
			: key.startsWith(DELETING)
			? DELETING
			: null;
		if (prefix == null) continue;
		const id = key.slice(prefix.length);
		if (!validId(id) || localArea.read(key) !== "yes") continue;
		(prefix === PREFIX ? saved : prefix === STARTING ? starting : deleting).add(id);
	}
	return { saved, starting, deleting };
}

/** Keep a discoverable row through interrupted storage cleanup, including
 * workspaces that did not have a saved choice mark before deletion. */
export function markWorkspaceDeletion(id: string): LocalRefusal | null {
	return localArea.write(DELETING + id, "yes");
}

/** Forget what this browser marked about workspace `id` once its data is
 * gone. The last-opened hint is validated against the remaining choice
 * mark, because another workspace can write the shared hint at any time. */
export function forgetWorkspaceMarks(id: string): LocalRefusal | null {
	return sessionArea.removeIf(TAB, id) ??
		sessionArea.removeIf(RESUME, id) ??
		localArea.remove(PREFIX + id) ??
		localArea.remove(STARTING + id) ??
		localArea.remove(DELETING + id);
}
