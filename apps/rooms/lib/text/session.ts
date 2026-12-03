// The session chooser: the first screen a browser holding nothing meets, and
// the two acts under it that take saved state away.
//
// A session is where this browser's rooms, messages and settings live. It is
// the one protocol term on this screen that is also an ordinary English word,
// so it stands without explanation. Everything else is named for what it does.

import type { FailureWords } from "./failure.ts";
import type { RoomsErrorCode } from "../error_codes.ts";

export const sessionSetupTitle = "Choose a session";
export const sessionSetupLead =
	"Your rooms, messages and settings live in a session. Pick where this browser keeps its session.";

export const sessionLocalTitle = "This browser";
/** What is local is the session, not what you say. Messages in a room go to
 * the server like any chat app, so the row makes no privacy claim. It names
 * the cost of keeping the session here, which is the reason to pick the other
 * option. */
export const sessionLocalHint = "Clear the browser and your session is gone. There's no copy anywhere else.";
export const sessionLocalCommit = "Use this browser";
/** Said when the page could not open its session for a reason Rooms cannot
 * name. The browser console holds the cause, and the one act under it says
 * what to do. */
export const sessionDidNotOpen = "Something stopped this session from starting. The browser console has the details.";
/** The act under that notice on a page that has chosen no session. */
export const bootReload = "Reload";

export const sessionSharedTitle = "Shared session";
/** The reader pastes a link. That the link is a capability is true but not
 * what this row is for. */
export const sessionSharedHint = "Use a session another device or a server is already keeping.";
/** Named for what a reader pastes. The hint explains the form, for somebody
 * matching it against a printed capability. */
export const sessionSharedFieldLabel = "Session link";
export const sessionSharedFieldHint = "The ocapn:// link the other device or server printed.";
export const sessionSharedCommit = "Attach";

/** The option that is drawn shut. It shows the choice that will exist
 * instead of offering a control that would refuse. */
export const sessionSignInTitle = "Sign in";
export const sessionSignInHint =
	"Keep your session on a server and sign in from any device, instead of carrying a link around.";
export const sessionSignInState = "Not available";

/** The Rooms server line under the session choices. It is how this browser is
 * reached, so setup names it before anything opens. */
export const sessionServerName = "Rooms server";
export const sessionServerNone = "None yet. You need one to reach some addresses and to share links to this browser.";
export const sessionServerChoose = "Choose…";
/** The server dialog over setup. Nothing has opened, so saving keeps the
 * choice in place. Opened by Attach, it says why, and saving attaches. */
export const sessionServerTitle = "Choose a Rooms server";
/** What a Rooms server is, said once and composed into every dialog that
 * asks for one. */
export const serverModel =
	"A Rooms server is how this browser reaches addresses it can't open on its own, and how people reach it.";
export const sessionServerLead = `${serverModel} Test its address, then save it.`;
/** What an act needs a Rooms server for, said first in every ask. An address
 * or link is judged by its doors: one this browser opens itself needs no
 * server, and one it cannot open does. A link that leads to this browser, and
 * a direct message through the server, need the server because that is where
 * other people reach this browser. */
export const serverNeedAddress = "This browser can't reach this address on its own. A Rooms server can.";
export const serverNeedHome = "A blank address, or a name alone, means the home directory of the page's Rooms server.";
export const serverNeedLink = "A link to this browser works through its Rooms server.";
export const serverNeedDm = "Direct messages are set to go through the Rooms server.";
export const sessionServerAttachLead = `${serverNeedAddress} Test a server's address, and saving it attaches.`;
export const sessionServerSave = "Save";
export const sessionServerSaveAttach = "Save and attach";
/** The same dialog in the open workspace, opened by an act that needs a
 * Rooms server when the page has none: `need` is one of the needs above. The
 * session keeps its server, so saving reloads, and the act is waiting on the
 * other side. */
const serverAskHow = "Test a server's address, then save it to reload where you left off.";
export const serverAskFor = (need: string) => `${need} This page has none. ${serverAskHow}`;
/** The same ask after the door this browser opens by itself did not get
 * through: `door` says so, and a Rooms server is the other way in. */
export const serverAskAfterDoor = (door: string) => `${door} A Rooms server can reach it another way. ${serverAskHow}`;
/** The same ask after a direct line to `peer` found no route on a page with
 * no server: a route through a server is the other way to that person. */
export const serverAskAfterDirect = (peer: string) =>
	`No direct route to ${peer} opened. A Rooms server gives this browser another way to reach them. ${serverAskHow}`;

/** Device-wide deletion on session setup. */
export const sessionAdvanced = "Advanced";
export const sessionDeleteAsk = "Delete browser data…";
export const sessionChangeLabel = "Change saved browser data";
export const sessionDeleteSay =
	"Delete everything this page saved in this browser: sessions, messages, saved links, your preferences, and the theme this site's pages share? Anything kept on another device or server stays.";
export const sessionConfirmKeep = "Keep it";
export const sessionDeleteCommit = "Delete browser data";
/** Said on session setup when this browser's saved session can't be read, over
 * the option to start a separate workspace. */
export const sessionUnreadableSay =
	"This version of Rooms can't read this saved workspace. You can set up a separate workspace and keep the original on this device.";

export const savedWorkspaceTitle = "Saved on this device";
export const savedWorkspaceHint = "Resume a workspace with its rooms, messages and access.";
export const savedWorkspacesHint = "Each workspace keeps its own rooms and access.";
export const resumeWorkspace = "Resume workspace";
export const selectedWorkspaceRemoved = "The selected workspace was removed. You can choose another.";
/** Under a saved workspace this tab has open. */
export const workspaceOpenHere = "Open in this tab.";
/** Under a saved workspace another tab holds, which this one cannot open. */
export const workspaceOpenElsewhere = "Open in another tab. Close it there to open it here.";
/** Under the workspace this browser opened last. */
export const workspaceOpenedLast = "Opened last.";
export type WorkspaceDataGap = "setup-interrupted" | "missing";
export const workspaceSetupInterrupted =
	"Setup stopped before this workspace was saved. You can delete its remaining data.";
export const workspaceStorageMissing = "This workspace can be deleted. Its saved workspace data is missing.";
export const workspaceDeletionUnfinished = "Finish deleting this workspace to clear its remaining data.";
/** Deleting one saved workspace, asked on its row. */
export const workspaceDeleteAsk = (name: string) => `Delete ${name}…`;
export const workspaceDeleteSay =
	"Delete this workspace and its saved access from this browser? Shared browser history and copies on other devices or servers stay.";
export const workspaceDeleteCommit = "Delete workspace";
export const workspaceDeleteBlocked = "Deletion is waiting for the browser. Close the other tab using this workspace.";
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
	const first = [here, last].filter((id): id is string => id != null && choices.includes(id));
	return [...new Set([...first, ...choices])].map((id) => {
		const prefix = id.slice(0, 8);
		const held = id !== here && open.has(id);
		const said = id === here
			? workspaceOpenHere
			: held
			? workspaceOpenElsewhere
			: deleting.has(id)
			? workspaceDeletionUnfinished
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
export const browseWorkspaces = "Choose workspace…";
