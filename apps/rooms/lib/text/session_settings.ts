// The Session tab of Settings: what this browser is working from, where it
// could work instead, the access links a shared session hands out, the state
// file, message history, and the capabilities it holds.
//
// A reader meets these while deciding something about their own session, so
// each says what stays and what goes: a session that keeps running for
// everyone else, a browser that forgets, an archive that is not erased.

import { couldnt } from "./controls.ts";
import { accessAnswers } from "./access_answers.ts";
import { sessionSettingsLocation } from "./session_places.ts";

/** Message history: whether it is kept, and where. */
export const historyKeepLabel = "Keep message history";
export const historyOffSession =
	"New messages aren’t saved. They show up in whatever windows are open, and are gone after that.";
export const historyOnSession = "Messages are saved in this session.";
export const historyKeptByPeer = "New room and direct messages are kept by your archive peer.";
export const historyPeerConnecting = "Connecting to your archive peer.";
export const historyPeerUnavailable =
	"The archive peer you chose is unavailable. This session doesn’t save new messages in its place.";
/** Asked before turning it off. */
export const historyOnSessionOff = "Turning this off erases them and stops saving new ones.";
export const historyKeptByPeerOff =
	"Turning this off stops saving and erases this session’s own copy. The archive peer keeps its copy.";
export const historyKeep = "Keep saving";
export const historyErase = "Turn off and erase";
/** Which archive keeps it. */
export const historyArchivePeerTitle = "Archive peer";
export const historyChoosePeerAsk = "Choose…";
export const historyChangePeerAsk = "Change…";
export const historySessionArchive = "Session archive";
export const historySwitchBack = "Switch back";
export const historySwitchBackRefused = (why: string): string => couldnt("switch back to the session archive", why);
/** The card that takes an archive peer's link. */
export const historyArchivePeerLabel = "Archive peer link";
export const historyPeerModalLead =
	"A separate glowcap peer keeps your history. Rooms and message recipients never receive it.";
export const historyPeerLead =
	"A link that can read and write the archive. A new one starts keeping messages from now on, and doesn’t copy what’s already there.";
export const historyPeerSessionRetains =
	"This session retains the archive link across reloads and for every attached view.";
export const historyPeerCommit = "Use archive peer";
export const historyPeerTaken = "This archive peer keeps new history now.";

/** Rooms and settings: what this browser works from. */
export const currentSessionTitle = "Rooms and settings";
export const currentSessionPaused = "This link is paused.";
export const currentSessionAdmin = "This link can administer it.";
export const currentSessionInteract = "This link can interact with it.";
export const currentSessionObserve = "This link is read only.";
export const currentSessionHosted = "Hosted session";
export const currentSessionAttached = "Attached session";
export const currentSessionLocal = "Local session";
export const currentSessionHostedTag = "This browser is hosting";
export const currentSessionAttachedTag = "Session link";
export const currentSessionLocalTag = "This browser";
export const currentSessionHostedHint =
	"Open it anywhere else with the link below. Closing or reloading this page ends sharing.";
export function currentSessionAttachedHint(accessSaid: string): string {
	return `A session peer keeps this session, so you see the same rooms and settings wherever you open it. ${accessSaid}`;
}
export const currentSessionLocalHint = "Its rooms and settings stay on this device.";
export const currentSessionExportOrReset = "Export or reset…";
export const currentSessionExport = "Export a copy…";

/** Where this browser works: the moves between sessions. */
export const sessionMovesTitle = "Where this browser works";
export const sessionLeaveHostingSay =
	"This browser stops hosting. Everyone attached to it loses the session. Rooms and settings stay saved here.";
export const sessionLeaveSharedSay =
	"The shared session keeps running for everyone else, with its names. Rooms here are read-only until you join under a name of your own. Coming back needs the link again.";
export const sessionLeaveKeep = "Stay";
export const sessionStopHosting = "Stop hosting";
export const sessionDetachBrowser = "Detach browser";
export const sessionStopHostingAsk = "Stop hosting…";
export const sessionDetachAsk = "Detach…";
export const sessionShareAsk = "Share…";
export const sessionMoveAnother = "Another session";
export const sessionAttachAsk = "Attach…";
export const sessionMoveThis = "This session";
export const sessionMoveThisBrowser = "This browser";
export const sessionContinueLocallyAsk = "Continue locally…";
export const sessionAttachAnotherTitle = "Attach to another session";
export const sessionAttachTitle = "Attach a session";
export const sessionAttachHostingLead = "This browser shows the session the link names.";
export const sessionAttachSharedLead =
	"This browser moves to the session the link names, and shows what that session keeps.";
export const sessionAttachLocalLead =
	"A session peer keeps your rooms and settings, so every browser you attach sees the same rooms and settings.";
export const sessionAttachHostingHint =
	"A link for another session ends hosting for everyone attached here. A link for this same session leaves hosting as it is.";
export const sessionAttachSharedHint =
	"Your current session keeps running for everyone else. A second link to the same session swaps which one this browser uses.";
export const sessionAttachLocalHint =
	"An empty session takes this browser’s rooms and settings with it. One that already keeps rooms and settings shows those instead.";
export const sessionAttachCommit = "Attach this browser";

/** Session data: the state file. */
export const sessionDataSharedTitle = "Shared session data";
export const sessionDataLocalTitle = "Local session data";
export const sessionDataSharedAdminLead =
	"The rooms and settings everyone attached to this session shares, plus this browser’s own view preferences.";
export const sessionDataSharedLead =
	"The rooms and settings this link can see, plus this browser’s own view preferences. It can’t replace or reset them.";
export const sessionDataLocalLead = "The rooms, settings, and view preferences this browser keeps.";
export const sessionDataMessagesApart = "Messages are kept separately, under Message history.";
export const sessionDataExportTitle = "Export a copy";
export function sessionDataIncludeCapabilitiesSaid(shared: boolean): string {
	return `The file will also hold the selected links that grant access to rooms, operations, moderation, your bots, and any archive${
		shared ? " in the shared session" : ""
	}. Anyone with the file could use them. It doesn’t include session management.`;
}
export const sessionDataExport = "Export state";
export const sessionDataImportTitle = "Replace from a file";
export const sessionDataImportSharedHint =
	"Importing replaces the shared session’s rooms and settings, for everyone attached. A file with saved links brings the access they give.";
export const sessionDataImportLocalHint =
	"Importing replaces this browser’s rooms and settings. A file with saved links brings the access they give.";
export const sessionDataImport = "Import state";
export const sessionDataImported = (name: string) => `Imported ${name}.`;
export const sessionDataClearSharedTitle = "Empty this session for everyone";
export const sessionDataClearLocalTitle = "Empty this session";
export const sessionDataClearSharedHint =
	"Everyone attached starts again from no rooms and no settings. The session itself stays, and message archives aren’t erased.";
export const sessionDataClearLocalHint =
	"This session forgets its rooms, settings, and saved links. This browser stays on the empty session. Rooms on servers aren’t erased.";
export const sessionDataClearSharedLabel = "Empty this session for everyone";
export const sessionDataClearLocalLabel = "Empty this session";
export const sessionDataClearSharedSay = "Every attached browser sees an empty session the moment this goes through.";
export const sessionDataClearLocalSay =
	`Messages already saved stay in this browser. Turning off ${historyKeepLabel} erases them.`;
export const sessionDataClearSharedCommit = "Empty for everyone";
export const sessionDataClearLocalCommit = "Empty this session";
export const sessionDataClearSharedAsk = "Empty for everyone…";
export const sessionDataClearLocalAsk = "Empty this session…";
export const sessionDataClearSharedDone = "Emptied. Everyone attached is on the empty session now.";
export const sessionDataClearLocalDone = "Emptied. This browser is on an empty session now.";

/** Holdings: the capabilities this session has. The lead is in `ops.ts` and
 * the access title is in `settings.ts`. */
export const holdingsCopyHosted = "Copy the hosted session link";
export const holdingsCopyAttached = "Copy the attached session link";
export const holdingsLinkPending = "This session’s link shows here once Rooms reaches the session.";
export const holdingsLinkUnread = (why: string): string => `Rooms couldn’t read this session’s link: ${why}`;
export const holdingsSavedTitle = "Saved room links";
export const holdingsSavedEmpty = "This session has no saved room links.";
export const holdingsEntryLink = "Entry link";
export const holdingsModerator = "Moderator";
export const holdingsManager = "Manager";
export const holdingsOpenRoomControls = "Open room controls";
export const holdingsBotTitle = "Your bots";
export const holdingsBotLink = "Operator link";
/** Where a session link goes instead. */
const sessionLinkElsewhere = `For a session link, choose ${sessionAttachAsk} in ${sessionSettingsLocation}.`;
export const holdingsBotLinkHint =
	`Paste the contents of operator.link from the bot’s directory. Anyone with this link can read, approve or stop work across all its conversations. ${sessionLinkElsewhere}`;
export const holdingsBotStopped = (reason: string) =>
	reason === "refused" || reason === "gone" || reason === "retired"
		? `This link didn’t open a bot. Use operator.link from the bot’s directory. ${sessionLinkElsewhere}`
		: "Rooms couldn’t reach a live bot at this link. Check that the bot is running and try again.";
export const holdingsBotAdd = "Add bot";
export const holdingsBotEmpty = "No bot yet.";
export const holdingsBotUnavailable = "Rooms couldn’t read the saved operator link.";
export const holdingsBotForget = "Forget";
export const holdingsBotForgetAsk = "Forget…";
export const holdingsBotForgetLabel = "Forget this bot";
export const holdingsBotForgetSay =
	"This session drops the bot and its operator link. The bot keeps running. To list it again, paste operator.link again.";
export const holdingsBotKeep = "Keep bot";
/** Why a saved bot does not open: this page may not read the links it keeps. */
export const holdingsBotHidden =
	`To open a bot, attach to this session with the “${accessAnswers.shareCustody}” permission.`;
/** The session card's acts. What each line is about is named in
 * `session_places.ts` where the page says it elsewhere too. */
export const sessionChangesAct = "Review…";
export const sessionAccessName = "Access";
export const sessionAccessAct = "Manage…";
export const sessionDataName = "Session data";

export const sessionMoveRefused = (why: string): string => couldnt("move this browser’s session", why);
export const accessHoldRefused = (why: string): string => couldnt("add that access", why);
