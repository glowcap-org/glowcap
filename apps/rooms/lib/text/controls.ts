// The things you press, and what a screen reader calls them.

export const subjectChange = "Change the subject";
export const subjectClear = "Take the subject down";
export const subjectCopyLink = "Copy the subject’s link";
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
export const avatarLabel = "Your avatar. Choosing one isn’t available.";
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
export const composerEditingFiles = "Editing this message’s files";
export const composerEditingMessage = "Editing a message";
export const composerJoining = "Joining…";
export const composerRestoreAccess = "Restore access…";
export const composerJoin = "Join";
export const composerRetryJoining = "Retry joining";
/** What did not happen, and why. */
const couldnt = (act: string, why: string) => `Rooms couldn’t ${act}. ${why}`;
export const composerJoinRefused = (room: string, why: string): string => couldnt(`rejoin ${room}`, why);
export const directReconnectRefused = (name: string, why: string): string => couldnt(`reconnect with ${name}`, why);
export const standingRefused = (about: string, why: string): string =>
	couldnt(`change your standing${about === "you" ? "" : ` in ${about}`}`, why);
export const sessionMoveRefused = (why: string): string => couldnt("move this browser’s session", why);
export const savedMentionsRefused = (room: string, why: string): string =>
	couldnt(`stop the saved mentions in ${room}`, why);
export const accessChangeRefused = (name: string, why: string): string => couldnt(`finish your change to ${name}`, why);
export const accessHoldRefused = (why: string): string => couldnt("add that access", why);
export const connectionChoiceRefused = (why: string): string => couldnt("save your direct-message choice", why);
export const homeDirectoryRefused = (why: string): string => couldnt("change your home directory", why);
export const leaveRefused = (name: string, why: string): string => couldnt(`leave ${name}`, why);
export const closeDmRefused = (name: string, why: string): string => couldnt(`close your messages with ${name}`, why);
export const invitationTakeRefused = (room: string, why: string): string =>
	couldnt(`accept the invitation to ${room}`, why);
export const invitationDeclineRefused = (room: string, why: string): string =>
	couldnt(`decline the invitation to ${room}`, why);
export const revokeRefused = (name: string, why: string): string => couldnt(`revoke ${name}`, why);
export const profileRefused = (room: string, why: string): string => couldnt(`save your profile in ${room}`, why);
export const historyReadRefused = (name: string, why: string): string =>
	couldnt(`read the history ${name} shared`, why);
export const historyShareRefused = (name: string, why: string): string =>
	couldnt(`share the history with ${name}`, why);
export const publishRefused = (room: string, why: string): string => couldnt(`publish ${room}`, why);
export const roomAccessRefused = (room: string, why: string): string => couldnt(`change access to ${room}`, why);
export const kickRefused = (name: string, room: string, why: string): string =>
	couldnt(`remove ${name} from ${room}`, why);
export const unbridgeRefused = (room: string, why: string): string => couldnt(`unbridge ${room}`, why);
/** Beside the name of a field a form can be sent without. */
export const fieldOptional = "Optional";
/** Under a field a form was sent without and cannot be. */
export const fieldRequired = "Fill this in first.";
/** After a refused send, when the form had cleared a secret it was given. */
export const secretNotKept = "The secret you entered wasn’t kept, so enter it again.";
/** A missing field, where the sentence stands apart from it. */
export const fieldRequiredNamed = (field: string): string => `Fill in “${field}” first.`;
/** The button `action` names, and what it was pressed for when that is not in its name. */
export function pressRefused(action: string, why: string, about = ""): string {
	return `“${action}”${about === "" ? "" : ` for ${about}`} didn’t go through. ${why}`;
}
export const workspaceDeleteRefused = (why: string): string => couldnt("delete that saved workspace", why);
export const gatewayRemoveRefused = (channel: string, connection: string, why: string): string =>
	couldnt(`remove ${channel} from ${connection}`, why);
export const gatewayCloseRefused = (connection: string, why: string): string => couldnt(`close ${connection}`, why);
export const listenerUpRefused = (transport: string, why: string): string =>
	couldnt(`bring up the ${transport} listener`, why);
export const listenerDownRefused = (transport: string, why: string): string =>
	couldnt(`take down the ${transport} listener`, why);
export const operationsLinksRefused = (why: string): string => couldnt("save your operations links", why);
export const botAddRefused = (why: string): string => couldnt("add the bot", why);
export const botForgetRefused = (why: string): string => couldnt("forget one of your bots", why);
export const liveAnswerRefused = (why: string): string => couldnt("send your answer to the bot", why);
export const liveDeclineRefused = (why: string): string => couldnt("decline the bot’s question", why);
export const liveStopRefused = (why: string): string => couldnt("stop the bot’s turn", why);
export const liveSettingRefused = (why: string): string => couldnt("change the bot’s setting", why);
export const terminalStopRefused = (why: string): string => couldnt("stop the command", why);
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
