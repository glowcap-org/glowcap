// The join card: the sentence over the fields, and the fields' own hints.
//
// The lead carries the ordinary act, which is naming a room. The alternatives
// (another directory's OCapN locator, a room entry link) belong on the address
// field, where a reader who has one in hand puts it.

import type { RoomPreset } from "../room/policy.ts";

/** The lead when the reader has nothing in hand: type a name and go. The
 * second sentence explains why there is no separate "create a room" step:
 * entering a name creates the room. */
export const joinLeadPlain =
	"There’s no account to make. Type a room name to watch or join it. If no room has that name yet, joining makes one.";

/** The lead when a link decided the destination. The reader did not choose
 * this room, so the card says what it shows before asking for anything. */
export const joinLeadLink = "This link opens one room. The name below is only what you’ll call it here.";

/** The directory this page was served with, where a lead names it. */
export const joinOwnDirectory = "this page’s directory";

export function joinLeadNamedRoom(room: string, where: string): string {
	return `This address opens #${room} in ${where}.`;
}

export function joinLeadNamedDirectory(where: string): string {
	return `This address reaches ${where}. Name a room to enter there.`;
}

export function joinLeadPressedRoom(room: string, where: string): string {
	return `This is #${room} in ${where}.`;
}

/** On the name field, not in the lead. A join nickname is the directory-wide
 * identity that rooms and direct messages share. Saying so here keeps a later
 * join from looking like a room-local rename. */
export const joinNickLabel = "Display name";
export const joinNickHint = "Your name on this server, in rooms and direct messages. Nobody else here can be using it.";
export const joinNickAside = "A nickname is fine.";
/** Under the name while the room is one the reader already has, which opens
 * without asking for one. */
export const joinNickHeld = "This room is already in your list, so it just opens.";
/** In place of the aside while the room can be watched without a name. */
export const joinNickBlank = "Leave it blank to watch without joining.";
export const joinNeedsName = "Enter a display name to join.";
export const nameAskNeeded = "Enter a display name.";

/** The address field's hint, where the two pasted forms belong. */
export const joinAddressLabel = "Address";
/** The hint when a blank address names nothing: no home directory and no
 * directory served with the page. */
const joinAddressHintRequired =
	"Paste a directory address to reach its rooms, or the link to one room somebody sent you.";
/** A blank address with no home directory to name, on a page with no Rooms
 * server whose directory it could mean: the field is what the reader fills. */
export const joinNeedsAddress =
	"Paste a directory’s address. Blank means the Rooms server’s home directory, and this page has none.";
/** The same, while the page's Rooms server is still being asked. */
export const joinNeedsAddressServerAsked = "Still waiting for your Rooms server to answer. Give it a moment.";
/** The same, once a read of the server failed. The server's card in Settings
 * says why, and the hint links to it. */
export const joinNeedsAddressServerQuiet =
	"Your Rooms server hasn’t named its directory. Settings says why, under Connection.";
/** The same, for a server that answered and has none. */
export const joinNeedsAddressNoDirectory = "Your Rooms server has no directory. Paste a directory’s address.";
export const joinCheckServer = "Check your Rooms server";
/** Typed text that is neither a directory's locator nor a room link. The
 * hint under the field says what to paste, so this only says what it is not. */
export const joinNotAnAddress = "That isn’t a directory’s address or a room link.";
/** A pasted link shaped like a room link whose parts do not name a room. */
export const joinNotARoomLink = "That link doesn’t open a room. Check that it is all there, from ocapn:// to the end.";
export const joinAddressHere = "Your Rooms server";
/** The address hint for what a blank field means: the home directory, named,
 * else the directory served with the page, else nothing. */
export function joinAddressHintFor(home: string | null, served: boolean):
	| string
	| { start: string; setting: string; end: string } {
	if (home == null && !served) return joinAddressHintRequired;
	return {
		start: "Leave blank to use your ",
		setting: home == null ? "Rooms server" : "home directory",
		end: `${home == null ? "" : `, ${home}`}. To reach another server’s rooms, paste its address or a room link.`,
	};
}
/** Offered while connecting a directory to a session whose home directory is
 * missing or disconnected. */
export const joinMakeHome = "Make this my home directory";
/** Leads a blank address's hint while the home directory is disconnected. The
 * link after it aims the card at the directory this server hosts, or opens the
 * setting that chooses home when this server has no other to offer or is away
 * itself. */
export const joinHomeAway = "Your home directory isn’t connected.";
export const joinUseServer = "Use your Rooms server’s directory";
export const joinChangeHome = "Change it in Settings";
/** When a link is already in the field there is nothing to choose, so the
 * label says what is there. */
export const joinLinkLabel = "Room link";

/** The card's title, the lead when the session cannot join, the access
 * control's spoken label, and the button's states. */
export const joinTitleConnect = "Connect to a directory";
export const joinTitleCreate = "Create a room";
export const joinTitleJoin = "Join a room";
export const joinTitleWatch = "Watch a room";
export const joinTitleJoinOrWatch = "Join or watch a room";
export const joinTitleOpen = "Open a room";
export const joinTitleJoinOrOpen = "Join or open a room";
export const joinLeadReadOnly = "Your session link lets you browse the shared rooms but not join one.";
export function joinAccessFixedLabel(standing: string, room: string): string {
	return `Room access: ${standing}. ${room} already exists, and its manager sets this.`;
}
export function joinAccessLabel(standing: string, next: string): string {
	return `Room access: ${standing}. Change to ${next}.`;
}
export const joinStopConnecting = "Stop connecting";
export const joinStopCreating = "Stop creating";
export const joinStopJoining = "Stop joining";
export const joinCallIt = "Call it";
export const joinReadOnlySession = "Read-only session";
export const joinChooseAnotherName = "Choose another name";
export const joinConnecting = "Connecting…";
export const joinConnect = "Connect";
export const joinCreating = "Creating…";
export const joinJoining = "Joining…";
export const joinCreateRoom = "Create room";
export const joinJoinRoom = "Join room";
export const joinWatchRoom = "Watch room";
export const joinOpenRoom = "Open room";
export const joinOpening = "Opening…";
export const joinStopOpening = "Stop opening";
export const joinBrowseLiveRooms = "Browse live rooms";
export const joinHideDirectories = "Hide your directories";
export const joinChooseDirectory = "Choose one of your directories";
export const joinNickTakenOnDirectory = "That name is already in use on this directory.";
export const joinNickTakenInRoom = "That name is already in this room.";

export const joinInstead = " instead.";

/** What the join card calls the room field from its resolved access. Each
 * kind names itself, whether the reader chose it or an existing room fixed it,
 * so the label always says which of the three the mark beside it stands at. */
export function roomFieldLabel(kind: RoomPreset): string {
	return kind === "private" ? "Private room" : kind === "moderated" ? "Moderated room" : "Open room";
}
/** The sidebar has no persistent field label beside its compact input, so its
 * placeholder names all three access choices. */
export function roomNamePlaceholder(kind: RoomPreset): string {
	return kind === "private" ? "private room name" : kind === "moderated" ? "moderated room name" : "open room name";
}

/** The question an act asks when its directory has no name for the reader. */
export const nameAskTitle = "Choose a name";
export const nameAskStop = "Stop waiting for this name";
export const nameAskAccept = "Accept invitation";
export const nameAskMessage = "Open message";
export const nameToJoin = (room: string) => (where: string): string => `You need a name in ${where} to join ${room}.`;
export const nameToPost = (room: string) => (where: string): string =>
	`You need a name in ${where} to post in ${room}.`;
export const nameToCreate = (room: string) => (where: string): string =>
	`You need a name in ${where} to create ${room}.`;
export const nameToAccept = (room: string) => (where: string): string =>
	`You need a name in ${where} to accept the invitation to ${room}.`;
export const nameToMessage = (peer: string) => (where: string): string =>
	`You need a name in ${where} to message ${peer}.`;
