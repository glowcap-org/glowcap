// The panel at the top of every conversation, and the line that says what the
// address above a conversation actually reaches.
//
// A person reads this more than anything else in the product. It answers three
// questions: how far back the messages go, who can get in, and who can read
// what you type.

/** The directory view, which takes commands instead of chat. */
export const conversationDirectory =
	"Rooms you join or watch show up in the list. Commands you type here act on this directory, and their results stay in this view.";

/** How far back the messages go, where "unasked" means no earlier history was asked for yet. */
type EarlierHistory = "unasked" | "loading" | "shown" | "empty" | "unavailable";

export function conversationBeginning(earlier: EarlierHistory): string {
	switch (earlier) {
		case "loading":
			return "You’re seeing messages from when you arrived. Checking for saved ones. ";
		case "shown":
			return "This conversation includes your saved messages. ";
		case "unavailable":
			return "Rooms couldn’t read your saved messages. ";
		default:
			return "You’re seeing messages from when you arrived. ";
	}
}

/** Who can get in. Private, moderated and open rooms say different things, so
 * each sentence shows only over its own kind of room. */
export const conversationPrivateRoom =
	"This room is private. It’s not listed and typing the name won’t get you in. Everyone here was sent a link, and /invite makes another to pass on.";

export const conversationPublicRoom = "Anyone who knows the name can join. Names here are only display names.";
export const conversationModeratedRoom =
	"Anyone who knows the name can watch, and an invitation lets somebody post. Names here are only display names.";

export const conversationJoiningRoom = "Joining this room. Its access policy and messages will appear when you arrive.";
/** A room still to be joined whose directory is not answering. */
export const conversationRoomDirectoryAway =
	"This room’s directory isn’t connected. Rooms keeps trying, and the room opens here once it answers.";

/** A relay carries ciphertext. A server hosting a session is an endpoint. */
export const conversationLiveDirect =
	"Messages travel between your sessions directly or through an encrypted relay. A server hosting either session can read them. This conversation follows the person, not the name.";

export const conversationPendingDirect =
	"Not open yet. Your first message asks the server to introduce you. If the name changed hands since, it won’t go through.";

export function conversationClosedDirect(nick: string): string {
	return `This conversation with ${nick} isn’t connected. Saved messages and your draft remain here. Reconnect checks that the name still belongs to the same person.`;
}

export const directNoRegistration = "This conversation has no directory entry to reconnect to.";
export const directDirectoryUnavailable = "The directory for this conversation is no longer held.";

/** What the address above a conversation reaches. It is not always the
 * conversation. */
export const reachDirect = "Set up through the server above. The conversation has no address of its own.";

export const reachRoomHeld =
	"You’re in for as long as this session lasts. The address above isn’t the room’s. Whoever manages the room can make a permanent link from Links.";

export function reachPublicRoom(room: string): string {
	return `${room} is a name on this server. Anyone who can reach the server can join by that name.`;
}

/** The spinner label over earlier messages, which a screen reader reads out. */
export const conversationLoadingEarlier = "Loading earlier messages";

/** Time suffixes beside message timestamps. */
export const messageTimeAm = "AM";
export const messageTimePm = "PM";

/** Presence as it is said by a person chip. */
export const presenceAway = "away";
export const presenceOnline = "online";
export const presenceOffline = "offline";
export const memberYouSuffix = " (you)";
export function presenceTitle(state: string, reason?: string): string {
	return reason === undefined || reason === "" ? state : `${presenceAway}: ${reason}`;
}

/** The part of the conversation card that loads after its head. */
export const convBodyPart = "conversation details";
/** The same part of a directory's card. */
export const directoryCardPart = "directory details";
export const memberCardPart = "member details";

export const factLineNotOpen = "Not open yet";
export const factLineClosed = "Closed";
export const factDmRelay = "Through the Rooms server, encrypted end to end";
export const factDmDirect = "Browser to browser, encrypted";
export function factCopyAddressFor(directory: string): string {
	return `Copy the address for ${directory}`;
}
export const factThisIs = "This is";
export const factYourName = "Your name";
export const membersTitle = "Members";
export const directoryConnection = "Connection";

/** The title bar over a conversation, and what its controls say aloud. */
export const titleNoRoomYet = "No room yet";
export function titleLeaveDirectory(name: string): string {
	return `Leave ${name}`;
}
export function titleAboutDirectory(name: string): string {
	return `About ${name}`;
}
export function titleLeavePrivateRoom(room: string): string {
	return `Leave the private room ${room}. You’ll need its link or a new invitation to return`;
}
export function titleLeaveRoom(room: string): string {
	return `Leave #${room}`;
}
export function titleCloseDm(nick: string): string {
	return `Close the direct message with ${nick}`;
}
export const titleDmEncrypted = "Encrypted";
export const titleDmEncryptedLong = "Direct · encrypted";
export const railHide = "Hide the rooms list";
export const railShow = "Show the rooms list";
export function titleMembersHere(count: number): string {
	return `Members, ${count} here`;
}
export function titleAboutRoom(room: string): string {
	return `About ${room}`;
}
export function titleAboutDm(nick: string): string {
	return `About the direct message with ${nick}`;
}

/** The sidebar's rows: what each one says aloud, and what a filtered list
 * says it is holding back. */
export const nothingMatches = "Nothing here matches the filter.";
export function heldBack(hidden: number): string {
	return hidden === 1 ? "1 more, hidden by the filter" : `${hidden} more, hidden by the filter`;
}
export function rowDirectoryPhase(phase: string): string {
	return `, directory ${phase}`;
}
export const rowJoining = ", joining";
export const rowNotJoined = ", not joined";
export const rowJoiningStatus = "joining";
/** Under the name of someone whose direct line is being opened. */
export const rowOpeningStatus = "opening";
/** The button that stops it, for a screen reader. */
export const rowStopOpening = (name: string): string => `Stop opening a direct message with ${name}`;
export function rowStopJoining(name: string): string {
	return `Stop joining ${name}`;
}
/** What opening a room its reader is out of leads to, at the end of its row:
 * the button's own verb (`ROOM_PRESS`), in one word. */
export const rowJoinStatus = "join";
export const rowRetryStatus = "retry";
export const rowRestoreStatus = "restore";
export function rowBridged(badge: string, from: string): string {
	return `, a bridged ${badge} channel via ${from}`;
}
export function rowBridgedFrom(from: string): string {
	return `, a bridged channel via ${from}`;
}
export const rowPrivateRoom = ", a private room";
export function rowOpen(named: string): string {
	return `Open ${named}`;
}
export function rowLeave(named: string, inDir: string, held: boolean): string {
	return `Leave ${named}${inDir}${held ? ". You’ll need its link or a new invitation to return" : ""}`;
}
export function rowTakingInvitation(from: string, label: string, onDir: string): string {
	return `Taking up ${from}’s invitation to ${label}${onDir}`;
}
export function rowTakeInvitation(from: string, label: string, onDir: string): string {
	return `Take up ${from}’s invitation to ${label}${onDir}`;
}
export function rowDeclineTitle(label: string): string {
	return `Decline ${label}`;
}
export function rowDeclineInvitation(from: string, label: string, onDir: string): string {
	return `Decline ${from}’s invitation to ${label}${onDir}`;
}
export function rowJoinRoomOn(name: string): string {
	return `Join a room on ${name}`;
}

/** Why the field under a conversation cannot send right now. */
export const cannotSendPaused = "You can’t send with this access.";
export const cannotSendReadOnly = "This session link is read-only. To send messages, use a link that allows posting.";
export const cannotSendDmClosed = "This direct message is closed.";
export const cannotSendRegistrationEnded =
	"This name is no longer held. Start a new conversation with whoever has it now.";
/** A read-only seat. It is in the room, unlike a reader who is out of it. */
export const cannotSendReadOnlySeat = "You can read this room but not post. An invitation lets you post.";
/** In the room and off its roster. */
export const cannotSendWatching = "You’re watching this room. Join to take part.";
/** A read-only seat on a bridged room. The bridge runs one way, so the seat
 * cannot post. It speaks in the bridge's terms because no invitation would
 * change that. */
export function cannotSendBridgeReadOnly(badge: string): string {
	return `This room is read-only. What’s said on ${badge} shows here, and nothing typed here goes back.`;
}
/** A member of a bridged room who is not on the network behind it. */
export function cannotSendOffBridge(badge: string): string {
	return `You aren’t linked to ${badge}, so you can read this room but not post.`;
}
export const cannotSendNotInPrivateRoom = "You aren’t in this private room. Restore access with a current link.";
export const cannotSendNotInRoom = "You aren’t in this room.";
export const cannotSendJoining = "Joining this room…";

/** Added when leaving drops work this page alone holds. */
export const leaveDropsUnsent = "What you haven’t sent there goes too.";
/** Work that went with a conversation closed somewhere else. */
export function unsentGone(where: string): string {
	return `${where} was closed, and what you hadn’t sent there went with it.`;
}
/** The same for every conversation, once a shared session lets this page read
 * none. A pause drops messages not sent and files, but keeps a typed draft. */
export const unsentGoneWithAccess =
	"Your access to this session stopped, and what you hadn’t sent in it went with your access.";
/** The same for conversations that ended while access was paused, when the
 * page no longer holds their names. */
export const unsentGoneInPause =
	"A conversation ended while your access was paused, and what you hadn’t sent there went with it.";

/** The directory card. */
export function directoryRoomsCount(rooms: number): string {
	return rooms === 1 ? "1 room" : `${rooms} rooms`;
}
export function directoryDirectCount(lines: number): string {
	return lines === 1 ? "1 direct message" : `${lines} direct messages`;
}
export const directoryNothingOpen = "Nothing is open on it.";
export function directoryThisCloses(what: string): string {
	return `This closes ${what}.`;
}
export const directoryAnd = " and ";
export function directoryLeaveLabel(name: string): string {
	return `Leave ${name}`;
}
export function directoryLeaveAsk(name: string): string {
	return `Leave ${name}?`;
}
export const directoryLeaveNameGoesBack = "You give up your nickname on this directory. Someone else can claim it.";
export const directoryLeaveKeep = "Stay";
export const directoryLeaveCommit = "Leave";
export const directoryRetrying = "Retrying…";
export const directoryRetry = "Retry connection";
export const directoryRetryStop = "Stop retrying";
export const directoryLeaveDoor = "Leave this directory…";
export const directoryNoNameYet = "Not yet: no name granted here";
export const directoryReachable = "Others can reach you here";
export const directoryNameNotGranted = "Not granted yet";
export const directoryRoomsYouAreIn = "Rooms you’re in";
export const directoryRoomsNone = "None";
export const directoryGrantedNameNote =
	"A directory grants your name only while you’re connected, and only on that directory.";

/** The roster beside a room. */
export function rosterManageIdentity(badge: string): string {
	return `Manage your ${badge} identity`;
}
export function rosterMessageDirectly(name: string): string {
	return `Message ${name} directly`;
}
export const rosterJoinARoom = "Join a room to see who is here.";
export const rosterWaiting = "Waiting for the room roster.";
/** The roster of a room whose directory is not connected, which nothing is sending. */
export const rosterDirectoryAway = "The roster arrives when this room’s directory is connected.";
// "Here" is the word this app uses for presence, on the topbar and under a
// name in the sidebar. "Seen" would read as a read receipt. When everybody
// known is here there is no second number to give. Watchers are
// counted in both numbers and are on no row, so the line says how many.
export function rosterHere(here: number, known: number, watching: number): string {
	if (watching === 0) return here === known ? `${here} here` : `${here} of ${known} here`;
	return here === known ? `${here} here, ${watching} watching` : `${here} of ${known} here, ${watching} watching`;
}

/** Where you are, on the foot and on a member's row. */
export function standingLabel(about: string, said: string): string {
	return `Your standing${about === "you" ? "" : ` in ${about}`}: ${said}`;
}
export function standingWhyLabel(about: string): string {
	return `Why you stepped away${about === "you" ? "" : `, in ${about}`}`;
}

/** What a room's mark says. */
export const markPrivateRoom = "A private room: it isn’t listed, and only people it was handed to are here";
export const markModeratedRoom = "A moderated room: it is listed, and its name lets people watch but not post";

/** Delivery state shown on the message it qualifies. */
export const messageEdited = "edited";
export const messageSending = "Sending";
export const messageSendingLong = "Sending…";
export function messageMention(name: string): string {
	return `Mention ${name}`;
}

/** The aside that marks a run of local answers in the log. */
export const onlyYou = "Only you";

/** The log and a message's own controls. */
export const logNewMessages = "New messages";
export const messageMore = "More for this message";
export function messageMoreFrom(from: string): string {
	return `More for this message from ${from}`;
}
export const messageCopyText = "Copy text";
export const messageDiscard = "Discard message";
/** Why a command was refused, once the composer holds something else. */
export function commandRefused(command: string, why: string): string {
	return `“${command}”: ${why}`;
}
export const messageWithdrawn = "Message withdrawn";
export const messageEdit = "Edit";
export const messageWithdraw = "Withdraw";
export const messageNotSent = "Not sent";
/** A message refused while the reader is in another conversation. */
export function messageRefusedIn(where: string, why: string): string {
	return `Your message to ${where}: ${why}`;
}
export const messageNotConfirmed = "Not confirmed";
/** For a message the conversation could not match to its first copy. */
export const messageMayRepeat = "Not confirmed. Sending it again may post it twice.";

/** The member card: who this is, what they are called where, and whether a
 * direct message can reach them. */
export const memberHereNow = "Here now";
export function memberAway(standing: string): string {
	return `Away: ${standing}`;
}
export const memberProfileLabels = { "": "", person: "Person", bot: "Bot", assisted: "Person and assistant" } as const;
export const memberYou = "You";
export const memberAMember = "A member";
export function memberOf(room: string): string {
	return `A member of ${room}`;
}
export const memberYourNames = "Your names";
export const memberNoNameYet = "No directory has granted you one yet";
export const memberGrantedBy = "Granted by";
export const memberNoDirectoryNamed = "No directory has granted this name";
export const memberDirectMessages = "Direct messages";
export const memberStanding = "Your standing";
export const memberPresence = "Presence";
export const memberNetwork = "Network";
export const memberOffline = "Offline";
export function memberAbout(name: string): string {
	return `About ${name}`;
}
export const memberNoDirectoryNamedYou = "No directory has named you yet";
export function memberCanMessage(name: string): string {
	return `You can message ${name} here`;
}
export const memberNotReachable = "Not reachable on this directory";
export function memberMessageDirectly(name: string): string {
	return `Message ${name} directly`;
}
export function memberManageBridgeIdentity(bridge: string): string {
	return `Manage your ${bridge} identity…`;
}

export const memberProfileText = {
	introduction: "Introduction",
	card: "Room introduction",
	type: "Member type",
	undeclared: "Unspecified",
	add: "Introduce yourself",
	edit: "Edit room profile",
	scope: "Visible to members of this room. Clear both fields to remove it.",
	singleLine: "Use a single line for your introduction.",
	save: "Save profile",
	saving: "Saving…",
	cancel: "Cancel",
	title: (room: string) => `Your profile in #${room}`,
} as const;

/** The names this sender has chosen to keep mentioning in a room. */
export const roomAudienceText = {
	keep: (names: readonly string[]) =>
		names.length === 1 ? `Keep mentioning @${names[0]}` : "Keep mentioning these members",
	keeping: "Saved mentions",
	stop: "Stop automatic mentions",
};
