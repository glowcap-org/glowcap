import type { CommandPowers } from "../../web/ui/state/commands/types.ts";
import { noDirectoryToGiveBack, noLineToChange, noLineToTakeBack, notOnADirectory } from "../../lib/text/commands.ts";

/** Powers that answer without acting, for running every command to see what it
 * says. Each returns the empty answer held by a fresh window. */
export const quietCommandPowers: CommandPowers = {
	say: () => {},
	joinRoom: () => notOnADirectory,
	joinLink: () => null,
	leaveHere: () => null,
	watchHere: () => null,
	directMessage: () => notOnADirectory,
	you: () => "",
	setRoomAudience: (_key, names) => Promise.resolve(names),
	setTheme: () => {},
	clearHere: () => {},
	ignore: () => {},
	unignore: () => false,
	ignored: () => [],
	editLast: () => noLineToChange,
	withdrawLast: () => noLineToTakeBack,
	setSubject: () => null,
	setAway: () => null,
	invite: () => null,
	kick: () => null,
	steward: () => null,
	roomLink: () => null,
	standingHere: () => "",
	directories: () => [],
	granted: () => new Set(),
	showRoster: () => {},
	liveRooms: () => new Map(),
	roster: () => [],
	quitDirectory: () => noDirectoryToGiveBack,
	aboutConversation: () => {},
};
