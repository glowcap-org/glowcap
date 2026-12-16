// The screen a person meets after something went wrong mid-change.
//
// The reader has just had a crash and has a decision to make. The decision is
// small: something you started may or may not have gone through, Rooms cannot
// check, so either say it did or drop it. The sentences here say that.

import type { SESSION_COMMAND_REQUIREMENTS } from "../session_content_data.ts";

export function recoveryLead(count: number): string {
	if (count === 0) return "There are no unfinished changes to review.";
	return count === 1
		? "Something you started didn't finish. Its row says where it stands."
		: "Some things you started didn't finish. Each row says where it stands.";
}

export const recoveryKeep = "Go back";

/** Where an unfinished operation stands, as a chip. */
export const recoveryStatus: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Waiting for a reply",
	committed: "Went through",
	unknown: "Outcome unknown",
	unsent: "Not sent",
	saving: "Went through",
	working: "In progress",
};
/** What the act on a row does, said under its name. */
export const recoveryRowHint: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Pick it back up to keep waiting for it.",
	committed: "Finish to keep what it returned in this session.",
	unknown: "Pick it back up to resume waiting for the original reply.",
	unsent: "It never left this session.",
	saving: "It's saved in the session. Finish to show it here.",
	working: "Rooms is still working on this one. It waits here in case it stops.",
};
export const recoveryPickUp = "Pick back up";
export const recoveryLetGoAsk = "Let go…";
export const recoveryLetGo = "Let go";
export const recoveryLetGoLabel = "Let this go?";
const letGoSay = {
	"receipt-lost": "Rooms stops asking and won't send it again.",
	"result-expired":
		"It went through, but what it returned won't be kept in this session. A room, link, or access it made won't be held here.",
	saving:
		"It went through and stays saved in the session. Rooms stops trying to show it here until the page next reads the session.",
	"not-sent": "It never went out. Rooms forgets it.",
};
/** What letting go of a send gives back to its message box: its words, and the
 * files the window that sent it still holds. */
export interface LetGoReturns {
	readonly words: boolean;
	readonly files: boolean;
}

/** Where what a send that did not go through, or may not have, gives back
 * ends up once it is let go. */
function returnsSay(ending: "receipt-lost" | "not-sent", returns: LetGoReturns): string {
	const what = returns.words && returns.files ? "words and files" : returns.files ? "files" : "words";
	const marked = ending === "not-sent" && returns.words ? "stay in the conversation, marked not sent, and " : "";
	const leaves = ending === "receipt-lost" ? ", and leave it if the room's copy arrives before you change them" : "";
	const placed = `Its ${what} ${marked}go back in the message box, after any message there${leaves}.`;
	return returns.files ? `${placed} Files come back only in the window that sent them.` : placed;
}

/** A change's kind: the catalog's name for its command, with a post of files
 * as `upload` and a change of a line's files as `refileLine`. */
export type ChangeKind = keyof typeof SESSION_COMMAND_REQUIREMENTS | "upload" | "refileLine";

const COPIED = "it stays done, and it shows as sent when the room's copy arrives.";
const LINE_SHOWS = "it stays done, and the message shows it when the room's copy arrives.";
const STANDING = "the status it set stays.";
const JOINED = "the session keeps the conversation it joined.";

const KEEPS_NOTHING = "it stays done.";

/** What a change that may have gone through keeps if it did, by its kind, as
 * the end of "If it already went through, …". Only a change the room makes a
 * copy of shows when that copy arrives. Every kind says it, so a new command
 * decides its own words. */
const wentThroughSay: Record<ChangeKind, string> = {
	say: COPIED,
	upload: COPIED,
	editLine: LINE_SHOWS,
	refileLine: LINE_SHOWS,
	withdrawLine: LINE_SHOWS,
	setDraft: "the session keeps the message it saved.",
	setStanding: STANDING,
	setRoomStanding: STANDING,
	setDirectoryStanding: STANDING,
	enterRoom: JOINED,
	acceptInvitation: JOINED,
	startDirect: JOINED,
	openManagedRoom: "the session keeps the room it created.",
	clearWorkspace: KEEPS_NOTHING,
	select: KEEPS_NOTHING,
	dismissInvitation: KEEPS_NOTHING,
	receiveRoomLinkInvitation: KEEPS_NOTHING,
	joinDirectory: KEEPS_NOTHING,
	leaveDirectory: KEEPS_NOTHING,
	setDirectoryNick: KEEPS_NOTHING,
	chooseDirectoryNickname: KEEPS_NOTHING,
	chooseHomeDirectory: KEEPS_NOTHING,
	joinRoom: KEEPS_NOTHING,
	openDirect: KEEPS_NOTHING,
	publishPeeredRoom: KEEPS_NOTHING,
	revokePeeredRoom: KEEPS_NOTHING,
	replaceOperationsCapabilities: KEEPS_NOTHING,
	replaceOperationsBundle: KEEPS_NOTHING,
	leaveConversation: KEEPS_NOTHING,
	closeDirect: KEEPS_NOTHING,
	setRoomProfile: KEEPS_NOTHING,
	declareBot: KEEPS_NOTHING,
	setRoomAudience: KEEPS_NOTHING,
	setEffectiveStanding: KEEPS_NOTHING,
	dropRoomModerator: KEEPS_NOTHING,
	dropRoomManager: KEEPS_NOTHING,
	submitRoomBridgeForm: KEEPS_NOTHING,
	setIgnoredNames: KEEPS_NOTHING,
	setIgnoredName: KEEPS_NOTHING,
	chooseHistoryRetention: KEEPS_NOTHING,
	chooseConnection: KEEPS_NOTHING,
	selectArchive: KEEPS_NOTHING,
	takeRoomLink: KEEPS_NOTHING,
	ensureRoomLink: KEEPS_NOTHING,
	linkRoom: KEEPS_NOTHING,
	takeRoomModerator: KEEPS_NOTHING,
	takeRoomManager: KEEPS_NOTHING,
	offerRoom: KEEPS_NOTHING,
	shareArchiveHistory: KEEPS_NOTHING,
	offerDurableArchive: KEEPS_NOTHING,
	revokeIssuedArchiveShare: KEEPS_NOTHING,
	setRoomSubject: KEEPS_NOTHING,
	setRoomAway: KEEPS_NOTHING,
	applyRoomProfile: KEEPS_NOTHING,
	retireRoomMembership: KEEPS_NOTHING,
	kickRoomMember: KEEPS_NOTHING,
	issueRoomModerator: KEEPS_NOTHING,
	recoverRoomManager: KEEPS_NOTHING,
	directReady: KEEPS_NOTHING,
	offerDirectInbox: KEEPS_NOTHING,
	operator: KEEPS_NOTHING,
	revokeManagedRoomAuthority: KEEPS_NOTHING,
	unregisterManagedRoom: KEEPS_NOTHING,
	setManagedRoomPolicy: KEEPS_NOTHING,
	operations: KEEPS_NOTHING,
};

/** What letting a row go does, by how the release will end it (`ending`),
 * for the change it asked (`kind`, or empty when the page holds no request).
 * A change that went through stays done, and stays saved in the session when
 * `saving`. A change that may have gone through is not sent again, and says
 * what it keeps if it did. A send says what it gives back to its message box
 * (`returns`), or null when it gives nothing back. Nothing here is undone. */
export function recoveryLetGoSay(
	ending: "result-expired" | "receipt-lost" | "not-sent",
	saving: boolean,
	returns: LetGoReturns | null,
	kind: ChangeKind | "",
): string {
	if (ending === "result-expired") return saving ? letGoSay.saving : letGoSay[ending];
	const kept = `If it already went through, ${kind === "" ? KEEPS_NOTHING : wentThroughSay[kind]}`;
	const said = ending === "receipt-lost" ? `${letGoSay[ending]} ${kept}` : letGoSay[ending];
	return returns == null ? said : `${said} ${returnsSay(ending, returns)}`;
}
export const recoveryFinish = "Finish";
/** Names a change an act on the card ended, with what became of it. */
export const recoveryEnded = (subject: string, outcome: string): string => `${subject}: ${outcome}`;
export const recoveryRetryUpdates = "Retry updates";
export const recoveryUpdatesStopped = (why: string): string =>
	`This list may be out of date because updates from the session stopped: ${why}`;

/** One retained operation in the reader's terms, from its original request. */
export function recoverySubject(
	name: string,
	args: readonly string[],
	conversation: (id: string) => string | null,
): string {
	const where = (id: string | undefined) => (id == null ? null : conversation(id));
	const quote = (text: string) => (text.length > 40 ? `“${text.slice(0, 39).trimEnd()}…”` : `“${text}”`);
	const inPlace = (text: string, id: string | undefined) => {
		const place = where(id);
		return place == null ? text : `${text} in ${place}`;
	};
	switch (name) {
		case "say":
			return inPlace(`Sending ${quote(args[1] ?? "")}`, args[0]);
		case "upload":
		case "sendFiles":
			return inPlace("Sending files", args[0]);
		case "editLine":
		case "refileLine":
			return inPlace("Changing a message", args[0]);
		case "withdrawLine":
			return inPlace("Taking back a message", args[0]);
		case "openManagedRoom":
			return `Creating ${args[1] ?? "a room"}`;
		case "startDirect":
			return `Starting a conversation with ${args[1] ?? "someone"}`;
		case "acceptInvitation":
			return "Accepting an invitation";
		case "ensureRoomLink":
			return inPlace("Making a room link", args[0]);
		case "issueRoomModerator":
			return inPlace("Making a moderator link", args[0]);
		case "publishPeeredRoom":
			return `Listing ${args[1] ?? "a room"}`;
		default:
			return "An earlier change";
	}
}

export const recoveryOperationDetails = "Operation details";

/** The list could not be read while the link is being replaced. The rows
 * stay, and the list reads again on its own once a link is back. */
export const recoveryListAway =
	"Rooms is reconnecting to this session, so the rest of its unfinished changes can't be read yet. They show here once it is back.";

/** The full list could not be read, so the list below is only what this tab
 * still holds and the count in the lead would be a guess. */
export function recoveryListUnread(failure: string): string {
	return `Rooms couldn't read the rest of this session's unfinished changes. ${failure}`;
}
