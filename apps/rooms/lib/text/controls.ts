// The things you press, and what a screen reader calls them.

export const subjectChange = "Change the subject";
export const subjectClear = "Take the subject down";
export const subjectCopyLink = "Copy the subject's link";
export const jumpToLatest = "Jump to latest messages";
export const composerStopEditing = "Stop editing this message";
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
/** Words and files one change gave back into a message box: those of a send
 * that may not have gone out (`uncertain`), of one that never went out
 * (`unsent`, or `typed` when it failed before it named its change), or of an
 * edit whose message is gone (`edit`), with its words (`words`), the files
 * this window holds (`files`), and how many files it no longer holds
 * (`lost`). */
export interface PlacedChange {
	readonly kind: "uncertain" | "unsent" | "typed" | "edit";
	readonly words: boolean;
	readonly files: boolean;
	readonly lost: number;
}

/** "the words of a message that …", or of several, with what became of it. */
function changesOf(changes: readonly PlacedChange[], what: (change: PlacedChange) => string): string[] {
	const counts = new Map<string, { change: PlacedChange; count: number }>();
	for (const change of changes) {
		const key = `${what(change)}|${change.kind === "uncertain"}`;
		const held = counts.get(key);
		if (held == null) counts.set(key, { change, count: 1 });
		else held.count++;
	}
	return [...counts.values()].map(({ change, count }) => {
		const went = change.kind === "uncertain"
			? "may not have gone out"
			: count === 1
			? "was never sent"
			: "were never sent";
		return `${what(change)}${count === 1 ? "a message" : `${count} messages`} that ${went}`;
	});
}

/** `parts` as one list, its first letter capitalized. */
function listed(parts: readonly string[]): string {
	const said = parts.length < 2 ? parts.join("") : `${parts.slice(0, -1).join(", ")} and ${parts.at(-1)}`;
	return said.charAt(0).toUpperCase() + said.slice(1);
}

/** Where the words and files the changes in one message box gave back went,
 * in one line naming each change. They fill an empty box, and otherwise
 * follow the message already there (`followed`). Files this window no longer
 * holds say so, with what to do. */
export function composerWordsPlaced(changes: readonly PlacedChange[], followed: boolean): string {
	const lost = changes.reduce((sum, change) => sum + change.lost, 0);
	const its = changes.length === 1 ? "Its " : "";
	const missing = lost === 0
		? ""
		: lost === 1
		? `${its || "A "}file did not come back to this window, so attach it again.`
		: `${its}${lost} files did not come back to this window, so attach them again.`;
	const back = changes.filter((change) => change.words || change.files);
	const edit = back.some((change) => change.kind === "edit");
	const sent = changesOf(
		back.filter((change) => change.kind !== "edit"),
		(change) => `the ${change.words && change.files ? "words and files" : change.files ? "files" : "words"} of `,
	);
	const subject = listed(edit ? ["your words", ...sent] : sent);
	const said = [
		edit ? "The message you were changing is gone." : "",
		back.length === 0
			? ""
			: followed
			? `${subject} are in the message box, after the message you were writing.`
			: `${subject} are back in the message box.`,
		back.length !== 0 ? "" : `${listed(changesOf(changes, () => ""))} had files.`,
		missing,
	];
	return said.filter((part) => part !== "").join(" ");
}

/** Files a change gave back into this window's box, whose words were sent
 * from another window. */
export const filesFromElsewhere = "These files are from a message sent in another window.";

/** Words that came back while the box held an edit, which went to the
 * message the edit set aside. */
export const composerWordsAside = "Words that came back are in the message you set aside.";

export const returnedFilesClose = "Close this note";

export const messageWithdrawing = "Withdrawing message…";

export function controlInProgress(action: string): string {
	return action === "" ? "Working" : `In progress: ${action}`;
}

export const messageEditing = "Editing message…";
export function copyNamed(what: string): string {
	return `Copy ${what}`;
}
