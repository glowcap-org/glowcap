// The list of workspaces saved on this device, on session setup and in the
// session's settings. It loads with either.

import type { RoomsErrorCode } from "../error_codes.ts";
import type { FailureWords } from "./failure.ts";
import { workspaceDeletionUnfinished } from "./session.ts";

/** Said on session setup when this browser's saved session can't be read, over
 * the option to start a separate workspace. */
export const sessionUnreadableSay =
	"This version of Rooms can’t read this saved workspace. You can set up a separate workspace and keep the original on this device.";

/** Under a saved workspace this tab has open. */
export const workspaceOpenHere = "Open in this tab.";
/** A Store lock is held during startup, use, and removal. */
const workspaceInUse = "In use. If it’s open in another tab, close it there to open it here.";
/** Under the workspace this browser opened last. */
const workspaceOpenedLast = "Opened last.";
export type WorkspaceDataGap = "setup-interrupted" | "missing";
const workspaceSetupInterrupted = "Setup stopped before this workspace was saved. You can delete its remaining data.";
export const workspaceStorageMissing = "This workspace can be deleted. Its saved workspace data is missing.";
/** A delete's own words for the failures it meets, where the catalog's are
 * about opening a workspace. */
export const deletingWorkspace: ReadonlyMap<RoomsErrorCode, FailureWords> = new Map([
	["workspace-already-open", {
		summary: "This workspace is open in another tab.",
		action: "Close it there, then delete it.",
	}],
]);
/** One row per saved workspace: this tab's first, then the last opened. A
 * workspace is named by the start of its id, or the whole id when two share
 * that start. `open` is every workspace some tab holds, this one included. */
export function savedWorkspaceOptions(
	choices: readonly string[],
	last: string | null,
	here: string | null,
	open: ReadonlySet<string>,
	dataGaps: ReadonlyMap<string, WorkspaceDataGap> = new Map(),
	deleting: ReadonlySet<string> = new Set(),
) {
	const prefixes = new Set<string>();
	const shared = new Set<string>();
	for (const id of choices) {
		const prefix = id.slice(0, 8);
		if (prefixes.has(prefix)) shared.add(prefix);
		prefixes.add(prefix);
	}
	const ordered = new Set<string>();
	for (const id of [here, last]) {
		if (id != null && choices.includes(id)) ordered.add(id);
	}
	for (const id of choices) ordered.add(id);
	return [...ordered].map((id) => {
		const prefix = id.slice(0, 8);
		const held = id !== here && open.has(id);
		const said = id === here
			? workspaceOpenHere
			: deleting.has(id)
			? workspaceDeletionUnfinished
			: held
			? workspaceInUse
			: dataGaps.get(id) === "setup-interrupted"
			? workspaceSetupInterrupted
			: dataGaps.has(id)
			? workspaceStorageMissing
			: id === last
			? workspaceOpenedLast
			: "";
		// No tab may hold a workspace while it is deleted, this one included.
		const deletable = id !== here && !open.has(id);
		return {
			id,
			name: `Workspace ${shared.has(prefix) ? id : prefix}`,
			said,
			available: !held && !dataGaps.has(id) && !deleting.has(id),
			deletable,
		};
	});
}
export const separateWorkspace = "Set up a separate workspace";
