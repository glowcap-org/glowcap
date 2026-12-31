// What a conversation's card says: its facts, who can enter, leaving it, and
// getting back into a room. It loads with the card.

import { couldnt } from "./controls.ts";

export const archiveShareWith = "Share with";

export const archiveHistoryTitle = "Archive history";
export const archiveShareCopy = "Copy the archive link";
export const historyReadRefused = (name: string, why: string): string =>
	couldnt(`read the history ${name} shared`, why);
export const historyShareRefused = (name: string, why: string): string =>
	couldnt(`share the history with ${name}`, why);

/** The facts on a conversation card. */
export const factPrivateRoom = "Private room";
export const factPublicRoom = "Public room";
export const factModeratedRoom = "Moderated room";
export const factDirectMessage = "Direct message";
export const factDirectory = "Directory";
export const factLineOpen = "Open";
export const factDirectoryAddress = "Directory address";
export const factCopyRoomLink = "Copy the room link";
export const factIrcChannel = "IRC channel";
export function factBridgedVia(origin: string): string {
	return `Bridged via ${origin}`;
}
export const factSubject = "Subject";
export const factSubjectNone = "None set";
export const factSubjectLink = "Subject link";
export const factMembersHere = "Members here";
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
/** Leaving a conversation from its card. */
export const leaveDmAsk = "Close this conversation";
export const leaveRoomAsk = "Leave this room";
export const leaveDmCommit = "Close";
export const leaveRoomCommit = "Leave";
export function leaveDmSay(nick: string): string {
	return `Close the direct message with ${nick}? You can start a new one from the room.`;
}
export function leavePrivateRoomSay(room: string): string {
	return `Leave ${room}? You’ll need its link or a new invitation to return.`;
}
/** Leaving a private room nobody else is in. */
export const leaveDeletesRoom = "Nobody else is here, so the room and its messages will be deleted.";
export const leaveDeletesRoomSoon =
	"Nobody else is here now. The room and its messages will be deleted, unless somebody who lost their connection in the last few minutes comes back.";
export function leaveRoomSay(named: string): string {
	return `Leave ${named}? You can come back by its name.`;
}
export const accessModeratedSaid = "Anyone with the name can come and watch. Only an invitation lets somebody post.";
export const accessPrivateSaid =
	"The name gets nobody in. A room link or an invitation still does. The room is deleted once nobody is in it.";
export const accessOpenSaid = "Anyone with the name can come in and post.";
export const accessTitle = "Room access";
/** Stops taking part in a room without leaving it. **Join** undoes it. */
export const watchInstead = "Watch instead";
export const watchInsteadBusy = "Switching…";
/** The change that takes a room to each access, before the press and while the
 * directory is asked. */
export const accessToOpen = "Open to everyone";
export const accessToModerated = "Make moderated";
export const accessToPrivate = "Make private";
export const accessOpening = "Opening to everyone…";
export const accessModerating = "Making moderated…";
export const accessClosing = "Making private…";
export const accessOpen = "Open";
export const accessModerated = "Moderated";
export const accessPrivate = "Private";

/** Getting back into a room a saved session remembers. The private case
 * needs care: a name is not enough, and rejoining a public room by name can
 * land somewhere else. */
export const recoveryPrivateNeedsLink = "This private room needs a current link. The name on its own won’t find it.";
export const recoveryPrivateSaved = "Join this private room with its saved link, or paste a current one.";
const rejoinByName = "Rejoining by name may reach a different room that uses the name now.";
/** The room's link was revoked, and its directory does not list the name. */
export const recoveryLinkRevoked = "This room’s link was revoked. Ask someone in the room for a current one.";
/** The same, for whoever holds the room's manager link. */
export const recoveryLinkRevokedManaged =
	"This room’s link was revoked. You manage the room, so you can create a new link below and join with it.";
/** The room's link was revoked, and the directory lists the name as open. */
export const recoveryLinkRevokedListed = `This room’s link was revoked. ${rejoinByName}`;
/** A spent invitation whose room name the directory lists as open to join. */
export const recoverySpentListed = `This invitation can’t be used again. ${rejoinByName}`;
export const recoveryLinkLabel = "Current room link";
/** Why a keepable link is not on offer: no archive peer is chosen, or the
 * chosen one is not connected. */
export const archiveNeedsPeer = "The built-in session archive can’t make a lasting link. An archive peer can.";
export const archiveChoosePeer = "Choose an archive peer";
export const archivePeerAway = "Your archive peer makes this link, and it isn’t connected.";
/** Restoring a room a saved session remembers. */
export const roomRecoveryTitle = "Restore room access";
export const recoveryUseCurrent = "Use current link";
export const recoveryRejoinByName = "Rejoin by name";
