// The panel at the top of every conversation, and the line that says what the
// address above a conversation actually reaches.
//
// A person reads this more than anything else in the product. It answers three
// questions: how far back the messages go, who can get in, and who can read
// what you type.

/** The directory view, which takes commands instead of chat. */
export const conversationDirectory =
	"Rooms you join show up in the list. Commands you type here run on this server and their results stay in this view.";

/** How far back the messages go, where "unasked" means no earlier history was asked for yet. */
export type EarlierHistory = "unasked" | "loading" | "shown" | "empty" | "unavailable";

export function conversationBeginning(earlier: EarlierHistory): string {
	switch (earlier) {
		case "loading":
			return "You're seeing messages from when you joined. Checking for earlier ones. ";
		case "shown":
			return "This conversation includes messages saved before you joined. ";
		case "empty":
			return "Nothing was saved before you joined. ";
		case "unavailable":
			return "The room didn't send earlier messages. ";
		default:
			return "You're seeing messages from when you joined. ";
	}
}

/** Who can get in. Private, moderated and open rooms say different things, so
 * each sentence shows only over its own kind of room. */
export const conversationPrivateRoom =
	"This room is private. It's not listed and typing the name won't get you in. Everyone here was sent a link, and /invite makes another to pass on.";

export const conversationPublicRoom = "Anyone who knows the name can join. Your name here is just a display name.";
export const conversationModeratedRoom =
	"Anyone who knows the name can watch, and an invitation lets somebody post. Your name here is just a display name.";

export const conversationJoiningRoom = "Joining this room. Its access policy and messages will appear when you arrive.";
/** A room still to be joined whose directory is not answering. */
export const conversationRoomDirectoryAway =
	"This room's directory isn't connected. Rooms keeps trying, and the room opens here once it answers.";

/** A relay carries ciphertext. A server hosting a session is an endpoint. */
export const conversationLiveDirect =
	"Messages travel between your sessions directly or through an encrypted relay. A server hosting either session can read them. This conversation follows the person, not the name.";

export const conversationPendingDirect =
	"Not open yet. Your first message asks the server to introduce you. If the name changed hands since, it won't go through.";

export function conversationClosedDirect(nick: string): string {
	return `The connection to ${nick} ended. Saved messages and your draft remain here. Reconnect checks that the name still belongs to the same person.`;
}

export const directReconnect = "Reconnect";
export const directReconnectPart = "reconnect";
export const directReconnecting = "Reconnecting…";
/** What a reader whose link cannot act in the session can do about a direct
 * line it cannot reconnect: a closed line, or an opening whose outcome is
 * unknown. */
export const directReconnectNotYours =
	"This link can't reconnect it. Someone with a link that can act in this session can.";
/** What a reader whose link cannot act in the session can do about a
 * directory registration whose outcome is unknown. */
export const directoryRetryNotYours =
	"This link can't retry the connection. Someone with a link that can act in this session can.";
/** What a reader whose link cannot act in the session can do about a room
 * this session is not in. */
export const roomRecoveryNotYours = "This link can't rejoin it. Someone with a link that can act in this session can.";
export const directPeerUnavailable = "The same person isn't connected here. You can still read saved messages.";
export const directNoRegistration = "This conversation has no directory entry to reconnect to.";
export const directDirectoryUnavailable = "The directory for this conversation is no longer held.";

/** What the address above a conversation reaches. It is not always the
 * conversation. */
export const reachDirect = "Set up through the server above. The conversation has no address of its own.";

export const reachRoomLink = "The room's own link. Anyone with it can get in. Not the server address above.";

export const reachRoomHeld =
	"You're in for as long as this session lasts. The address above isn't the room's. Whoever manages the room can make a permanent link from Links.";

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

/** The facts on a conversation card. */
export const factPrivateRoom = "Private room";
export const factPublicRoom = "Public room";
export const factModeratedRoom = "Moderated room";
export const factDirectMessage = "Direct message";
export const factDirectory = "Directory";
export const factLineOpen = "Open";
export const factLineClosed = "Closed";
export const factLineNotOpen = "Not open yet";
export const factDmRelay = "Through the Rooms server, encrypted end to end";
export const factDmDirect = "Browser to browser, encrypted";
export const factDirectoryAddress = "Directory address";
export function factCopyAddressFor(directory: string): string {
	return `Copy the address for ${directory}`;
}
export const factCopyRoomLink = "Copy the room link";
export const factThisIs = "This is";
export const factYourName = "Your name";
export const factIrcChannel = "IRC channel";
export function factBridgedVia(origin: string): string {
	return `Bridged via ${origin}`;
}
export const factSubject = "Subject";
export const factSubjectNone = "None set";
export const factSubjectLink = "Subject link";
export const factMembersHere = "Members here";
export const membersTitle = "Members";
export const directoryConnection = "Connection";
export const factLine = "Line";
export const factPath = "Path";
export function factPeopleHere(count: number): string {
	return count === 1 ? "1 person" : `${count} people`;
}
export const factLineLimit = "Message limit";
export function factUpToBytes(bytes: number): string {
	return `Up to ${bytes} bytes`;
}
/** What a message can carry here. It shows only when something ordinary is
 * missing, since an ordinary room carries everything. Files depend on this
 * membership. Previews and typing depend on what the room said it keeps. */
export const factCarries = "Messages here";
export function factCarriesSaid(files: boolean, previews: boolean, typing: boolean): string {
	const without: string[] = [];
	if (!files) without.push("files");
	if (!previews) without.push("link previews");
	if (!typing) without.push("typing indicators");
	const lead = files ? "Text and files" : "Text only";
	if (without.length === 0) return lead;
	const list = without.length === 1 ? without[0] : `${without.slice(0, -1).join(", ")} or ${without.at(-1)}`;
	return `${lead}. No ${list}.`;
}

/** The title bar over a conversation, and what its controls say aloud. */
export const titleNoRoomYet = "No room yet";
export function titleLeaveDirectory(name: string): string {
	return `Leave ${name}`;
}
export function titleAboutDirectory(name: string): string {
	return `About ${name}`;
}
export function titleLeavePrivateRoom(room: string): string {
	return `Leave the private room ${room}. You can only return if somebody hands it to you again`;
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
export function rowStopJoining(name: string): string {
	return `Stop joining ${name}`;
}
export const rowRetryStatus = "retry";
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
	return `Leave ${named}${inDir}${held ? ". You can only return if somebody hands it to you again" : ""}`;
}
export function rowTakingInvitation(from: string, label: string, onDir: string): string {
	return `Taking up ${from}'s invitation to ${label}${onDir}`;
}
export function rowTakeInvitation(from: string, label: string, onDir: string): string {
	return `Take up ${from}'s invitation to ${label}${onDir}`;
}
export function rowDeclineTitle(label: string): string {
	return `Decline ${label}`;
}
export function rowDeclineInvitation(from: string, label: string, onDir: string): string {
	return `Decline ${from}'s invitation to ${label}${onDir}`;
}
export function rowJoinRoomOn(name: string): string {
	return `Join a room on ${name}`;
}

/** Why the field under a conversation cannot send right now. */
export const cannotSendPaused = "You can't send with this access.";
export const cannotSendReadOnly = "This session link is read-only. To send messages, use a link that allows posting.";
export const cannotSendDmClosed = "This direct message is closed.";
export const cannotSendRegistrationEnded =
	"This name is no longer held. Start a new conversation with whoever has it now.";
export const cannotSendObserver = "You're here as an observer. An invitation lets you post.";
/** An observer seat on a bridged room. The bridge runs one way, so the seat
 * cannot post. It speaks in the bridge's terms because no invitation would
 * change that. */
export function cannotSendBridgeReadOnly(badge: string): string {
	return `This room is read-only. What's said on ${badge} shows here, and nothing typed here goes back.`;
}
export const cannotSendNotInPrivateRoom = "You aren't in this private room. Restore access with a current link.";
export const cannotSendNotInRoom = "You aren't in this room.";
export const cannotSendJoining = "Joining this room…";

/** Leaving a conversation from its card. */
export const leaveDmAsk = "Close this conversation";
export const leaveRoomAsk = "Leave this room";
export const leaveDmCommit = "Close";
export const leaveRoomCommit = "Leave";
export function leaveDmSay(nick: string): string {
	return `Close the direct message with ${nick}? Its messages go with it. You can start a new one from the room.`;
}
export function leavePrivateRoomSay(room: string): string {
	return `Leave ${room}? You can only return if somebody hands it to you again.`;
}
export function leaveRoomSay(named: string): string {
	return `Leave ${named}? You can come back by its name.`;
}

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
/** What a failed leave leaves, as a person names it: a room, a directory, or
 * a direct conversation. `directory` is the directory's name, and a room
 * carries it as `on` only when another room shown has the same name. */
export type LeftPlace =
	| { readonly of: "room"; readonly name: string; readonly on: string | null }
	| { readonly of: "directory"; readonly directory: string }
	| { readonly of: "direct"; readonly name: string };
function roomNamed(place: { name: string; on: string | null }): string {
	return place.on == null ? `#${place.name}` : `#${place.name} on ${place.on}`;
}
/** A removed room, directory, or direct conversation whose leave failed
 * and is still tried. */
export function leaveFailed(place: LeftPlace): string {
	switch (place.of) {
		case "room":
			return `Couldn't leave ${roomNamed(place)} yet`;
		case "directory":
			return `Couldn't leave ${place.directory} yet`;
		case "direct":
			return `Couldn't leave your conversation with ${place.name} yet`;
	}
}
/** Several removed rooms in `directory` whose leaves failed and are still
 * tried, named by `rooms`. */
export function leaveFailedRooms(directory: string, rooms: readonly string[]): string {
	return `Couldn't leave ${rooms.length} rooms in ${directory} yet: ${rooms.map((room) => `#${room}`).join(", ")}`;
}
/** Said after a leave the session still tries on its own. */
export const leaveKeepsTrying = "Rooms keeps trying.";
/** A changed room, directory, or direct conversation whose earlier
 * membership did not end. */
export function earlierMembershipHeld(place: LeftPlace): string {
	switch (place.of) {
		case "room":
			return `${roomNamed(place)} still holds your earlier seat`;
		case "directory":
			return `${place.directory} still holds your earlier name`;
		case "direct":
			return `Your earlier conversation with ${place.name} is still open`;
	}
}
/** A leave the place refused for good. What it would have ended stays
 * until the connection it was made over ends, which a restart of either
 * side does. */
export function leaveKept(place: LeftPlace): string {
	switch (place.of) {
		case "room":
			return `${roomNamed(place)} may keep your seat until its server or this session restarts`;
		case "directory":
			return `${place.directory} may keep your name until its server or this session restarts`;
		case "direct":
			return `Your conversation with ${place.name} may stay open until its server or this session restarts`;
	}
}
/** Any of these lines, with why the leave failed, and that the session still
 * tries it when it does. */
export function leaveFailedBecause(said: string, why: string, trying: boolean): string {
	const told = why === "" ? `${said}.` : `${said}. ${/[.!?…]$/.test(why) ? why : `${why}.`}`;
	return trying ? `${told} ${leaveKeepsTrying}` : told;
}
/** What a reader whose link cannot act in the session can do about a failed
 * leave: one the session still tries, or one refused for good. */
export function leaveNotYours(final: boolean): string {
	return `This link can't ${
		final ? "dismiss this" : "try leaving again"
	}. Someone with a link that can act in this session can.`;
}
export const leaveRetry = "Try leaving again";
export const earlierLeaveRetry = "Try leaving it again";
export const leaveRetrying = "Leaving…";
export const leaveDismiss = "Dismiss";
export const leaveDismissing = "Dismissing…";
export const directoryLeaveDoor = "Leave this directory…";
export const directoryNoNameYet = "Not yet: no name granted here";
export const directoryReachable = "Others can reach you here";
export const directoryNameNotGranted = "Not granted yet";
export const directoryRoomsYouAreIn = "Rooms you're in";
export const directoryRoomsNone = "None";
export const directoryGrantedNameNote =
	"A directory grants your name only while you're connected, and only on that directory.";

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
export const rosterDirectoryAway = "The roster arrives when this room's directory is connected.";
// "Here" is the word this app uses for presence, on the topbar and under a
// name in the sidebar. "Seen" would read as a read receipt. When everybody
// known is here there is no second number to give.
export function rosterHere(online: number): string {
	return `${online} here`;
}
export function rosterHereOf(online: number, known: number): string {
	return `${online} of ${known} here`;
}

/** Where you are, on the foot and on a member's row. */
export function standingLabel(about: string, said: string): string {
	return `Your standing${about === "you" ? "" : ` in ${about}`}: ${said}`;
}
export function standingWhyLabel(about: string): string {
	return `Why you stepped away${about === "you" ? "" : `, in ${about}`}`;
}

/** What a room's mark says, and the three answers the access control
 * offers. */
export const markPrivateRoom = "A private room: it isn't listed, and only people it was handed to are here";
export const markModeratedRoom = "A moderated room: it is listed, and its name lets people watch but not post";
export const accessModeratedSaid = "Anyone with the name can come and watch. Only an invitation lets somebody post.";
export const accessPrivateSaid = "The name gets nobody in. A room link or an invitation still does.";
export const accessOpenSaid = "Anyone with the name can come in and post.";
export const accessTitle = "Room access";
export const accessChange = "Change room access";
export const accessModerated = "Moderated";
export const accessPrivate = "Private";
export const accessOpen = "Open";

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
export const messageWithdrawn = "Message withdrawn";
export const messageNotSent = "Not sent";
export const messageNotConfirmed = "Not confirmed";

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
