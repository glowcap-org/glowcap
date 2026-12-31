// The commands an agent offers in its session, in the shape the composer lists
// a room's commands in, so a slash in the session completes the same way.
import type { Thread } from "../../../../lib/live/thread.ts";
import type { ListedCommand } from "../../content/complete.ts";

/** `commands` as the composer lists them. One with a hint takes an argument. */
export function listedCommands(commands: Thread["commands"]): ListedCommand[] {
	return commands.map(({ name, description, hint }): ListedCommand =>
		hint == null ? { name, summary: description } : { name, summary: description, needsArgument: true }
	);
}
