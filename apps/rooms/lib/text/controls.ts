// The things you press, and what a screen reader calls them.

export const subjectChange = "Change the subject";
export const subjectClear = "Take the subject down";
export const subjectCopyLink = "Copy the subject's link";
export const jumpToLatest = "Jump to latest messages";
export const composerStopEditing = "Stop editing this message";
export const composerReturnsDraft = "Your draft comes back once you send this";
export const composerReturnToDraft = "Go back to your draft";
export const composerFilesOnLine = "Files on this message";
export const composerAttachedFiles = "Attached files";
export const composerAttach = "Attach a file";
export const composerEmoji = "Insert emoji";
export const showHiddenText = "Show hidden text";
export const taskStatus = "Task status";
export const themeToggle = "Toggle light or dark theme";
export const railToggleLabel = "Rooms and direct messages";
export const frontPage = "The front page";
export const yourRooms = "Your rooms";
export const dmMarkTitle = "Direct message";
export const dmRemove = "Remove this direct message";
export const dmSectionTitle = "Direct messages";
export const railFilterLabel = "What the sidebar shows";
export const messageRetry = "Retry failed message";
export const messageSendAgain = "Send again";
export const discardChangesTitle = "Discard unsaved changes?";
export const archiveShareCopy = "Copy the archive link";
export const archiveShareWith = "Share with";
export const archiveHistoryTitle = "Archive history";
export const avatarLabel = "Your avatar. Choosing one isn't available.";
export const toastShow = "Show";
/** On text held to its lines: show the rest where it stands, and take it back. */
export const clampMore = "More";
export const clampLess = "Less";
/** Ends text cut before it reached the page. */
export const clampEllipsis = "…";
export const toastDismiss = "Dismiss";
export const noticesLabel = "Notices";
export const emojiLabel = "Emoji";
export const completionsLabel = "Completions";
export const messagesLabel = "Messages";
export const viewerLoading = "Loading";
export const modalClose = "Close";
export const standingHere = "Here";
export const standingAway = "Away";
export const standingReasonPlaceholder = "back in ten";
export const standingSay = "Say it";
export function standingFollow(what: string): string {
	return `Follow ${what}`;
}
/** The button on a form whose saving reloads the window. */
export const saveAndReload = "Save and reload";
/** What a pasted capability looks like, shown in an empty field. */
export const sturdyrefPlaceholder = "ocapn://…/s/…";

/** The composer: whom the field addresses, the bar over an edit, and the
 * button that sends, joins, or takes a message back. */
export function composerMessageDirectly(nick: string): string {
	return `Message ${nick} directly`;
}
export function composerMessageRoom(room: string): string {
	return `Message ${room}`;
}
export const composerCommandLike = "A command, like /help";
export const composerMessage = "Message";
export const composerCommand = "Command";
export const composerMessageUnavailable = "Message unavailable";
export const composerEmptiesLine = "Nothing left on this message: sending takes it back";
export const composerEditingFiles = "Editing this message's files";
export const composerEditingMessage = "Editing a message";
export const composerJoining = "Joining…";
export const composerRestoreAccess = "Restore access…";
export const composerJoin = "Join";
export const composerRetryJoining = "Retry joining";
export function composerJoinRefused(room: string, why: string): string {
	return `Rooms couldn’t rejoin ${room}. ${why}`;
}
export function standingRefused(about: string, why: string): string {
	return `Rooms couldn’t change your standing${about === "you" ? "" : ` in ${about}`}. ${why}`;
}
export function sessionMoveRefused(why: string): string {
	return `Rooms couldn’t move this browser’s session. ${why}`;
}
export function savedMentionsRefused(room: string, why: string): string {
	return `Rooms couldn’t stop the saved mentions in ${room}. ${why}`;
}
export function accessChangeRefused(name: string, why: string): string {
	return `Rooms couldn’t finish your change to ${name}. ${why}`;
}
export function homeDirectoryRefused(why: string): string {
	return `Rooms couldn’t change your home directory. ${why}`;
}
export function leaveRefused(name: string, why: string): string {
	return `Rooms couldn’t leave ${name}. ${why}`;
}
export function closeDmRefused(name: string, why: string): string {
	return `Rooms couldn’t close your messages with ${name}. ${why}`;
}
export function invitationTakeRefused(room: string, why: string): string {
	return `Rooms couldn’t accept the invitation to ${room}. ${why}`;
}
export function invitationDeclineRefused(room: string, why: string): string {
	return `Rooms couldn’t decline the invitation to ${room}. ${why}`;
}
export function revokeRefused(name: string, why: string): string {
	return `Rooms couldn’t revoke ${name}. ${why}`;
}
export function profileRefused(room: string, why: string): string {
	return `Rooms couldn’t save your profile in ${room}. ${why}`;
}
export function historyShareRefused(name: string, why: string): string {
	return `Rooms couldn’t share the history with ${name}. ${why}`;
}
export function publishRefused(room: string, why: string): string {
	return `Rooms couldn’t publish ${room}. ${why}`;
}
export function roomAccessRefused(room: string, why: string): string {
	return `Rooms couldn’t change access to ${room}. ${why}`;
}
export function kickRefused(name: string, room: string, why: string): string {
	return `Rooms couldn’t remove ${name} from ${room}. ${why}`;
}
export function unbridgeRefused(room: string, why: string): string {
	return `Rooms couldn’t unbridge ${room}. ${why}`;
}
export function bridgeActRefused(action: string, why: string): string {
	return `“${action}” didn’t go through. ${why}`;
}
export function gatewayRemoveRefused(channel: string, connection: string, why: string): string {
	return `Rooms couldn’t remove ${channel} from ${connection}. ${why}`;
}
export function gatewayCloseRefused(connection: string, why: string): string {
	return `Rooms couldn’t close ${connection}. ${why}`;
}
export function listenerUpRefused(transport: string, why: string): string {
	return `Rooms couldn’t bring up the ${transport} listener. ${why}`;
}
export function listenerDownRefused(transport: string, why: string): string {
	return `Rooms couldn’t take down the ${transport} listener. ${why}`;
}
export function operationsLinksRefused(why: string): string {
	return `Rooms couldn’t save your operations links. ${why}`;
}
export function botAddRefused(why: string): string {
	return `Rooms couldn’t add the bot. ${why}`;
}
export function botForgetRefused(why: string): string {
	return `Rooms couldn’t forget one of your bots. ${why}`;
}
export const composerTakeBack = "Take this message back";
export const composerSend = "Send";
export const composerReadDraft = "Read draft aloud";
export const composerStopReadingDraft = "Stop reading draft";
export const composerReadDraftFailed = "Couldn’t read this draft aloud.";
export const commandKeyApple = "⌘";
export const commandKeyControl = "Ctrl";

export const composerUnsynced = "Draft is kept in this tab. Sync has stopped.";
export const composerDraftConflict =
	"This conversation or its session draft changed. Copy any text you want to keep before replacing this tab’s draft.";
export const composerDraftConflictFiles = "Replacing the draft also removes its selected files.";
export const composerUseSessionDraft = "Use session draft";
export const composerRetrySync = "Retry sync";

export const messageWithdrawing = "Withdrawing message…";

export function controlInProgress(action: string): string {
	return action === "" ? "Working" : `In progress: ${action}`;
}

export const messageEditing = "Editing message…";
export function copyNamed(what: string): string {
	return `Copy ${what}`;
}
