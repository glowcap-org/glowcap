// What a conversation's card says: its facts, who can enter, leaving it, and
// getting back into a room. It loads with the card.

import { sessionSettingsLocation } from "./session_places.ts";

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
	return `Close the direct message with ${nick}? Its messages go with it. You can start a new one from the room.`;
}
export function leavePrivateRoomSay(room: string): string {
	return `Leave ${room}? You can only return if somebody hands it to you again.`;
}
export function leaveRoomSay(named: string): string {
	return `Leave ${named}? You can come back by its name.`;
}
export const accessModeratedSaid = "Anyone with the name can come and watch. Only an invitation lets somebody post.";
export const accessPrivateSaid = "The name gets nobody in. A room link or an invitation still does.";
export const accessOpenSaid = "Anyone with the name can come in and post.";
export const accessTitle = "Room access";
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
export const recoveryPrivateRetry = "Retry the saved link for this private room, or paste a current one.";
export const recoveryLinkRevoked =
	"The saved link was revoked. Rejoining by name may reach a different room that uses the name now.";
export const recoveryPublicRetry = "Retry joining this public room by name.";
/** A spent invitation whose room name the directory lists as open to join. */
export const recoverySpentListed =
	"This invitation was already used or has ended. A room with this name is listed, and rejoining by name joins that room. It may not be the one you were invited to.";
export const recoveryLinkLabel = "Current room link";
/** Why a keepable link is not on offer, and where to go about it.
 *
 * Three parts because the middle one is a control. The conversation card draws
 * this sentence and the choice it names is in Settings, so the control takes
 * the reader there. */
export const archiveNeedsPeerLead =
	"Needs an archive peer to hold it. The archive built into this browser can’t create one. Choose one in";
export const archiveNeedsPeerLink = sessionSettingsLocation;
export const archiveNeedsPeerAfter = ".";
/** Restoring a room a saved session remembers. */
export const roomRecoveryTitle = "Restore room access";
export const recoveryRestoring = "Restoring room…";
export const recoveryRetrySaved = "Retry saved link";
export const recoveryUseCurrent = "Use current link";
export const recoveryRejoinByName = "Rejoin by name";
