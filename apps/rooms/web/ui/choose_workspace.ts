// Choosing a workspace reloads the page onto it.
import type { LocalRefusal } from "../../lib/text/failure.ts";
import { coverForReload, finishCoveredReload } from "./boot.ts";
import { pinChosenWorkspace } from "./workspace_choice.ts";

/** Switch the browser's view to workspace `id`, or to setup's chooser when
 * `id` is null, without detaching or resetting its current session. The page
 * reloads in front of the opened workspace when `toFront`. */
export function chooseWorkspace(id: string | null, toFront = false): LocalRefusal | null {
	const refused = pinChosenWorkspace(id);
	if (refused != null) return refused;
	coverForReload();
	finishCoveredReload(toFront);
	return null;
}
