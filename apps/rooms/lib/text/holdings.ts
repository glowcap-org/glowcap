// What the Holdings tab says: what this session keeps, the links it holds and
// the archives it shares. It loads with the parts that draw it.

import { couldnt } from "./controls.ts";
import { historyReadAgain, historyTitle, sessionSettingsLocation } from "./session_places.ts";

/** Session message retention and the archive capability it selects. */
export const historyOffSession =
	"New messages aren’t saved. They show up in whatever windows are open, and are gone after that.";
export const historyOnSession = "Messages are saved in this session.";
/** Asked before turning it off. */
export const historyOnSessionOff = "Turning this off erases them and stops saving new ones.";
export const historyKeep = "Keep saving";
export const historyErase = "Turn off and erase";
export const historyKeepLabel = "Keep message history";
export const historyArchivePeerLabel = "Archive peer link";
export const historyArchivePeerTitle = "Archive peer";
export const historyBuiltInSession = "Built-in session archive";
export const historyPeerUnavailable =
	`That archive can’t be reached. When it returns, choose ${historyReadAgain} under ${historyTitle} in ${sessionSettingsLocation}.`;
export const historyPeerDurable = "Connected. Its saved link lets this session reconnect on its own.";
export const historyPeerConnecting = "Connecting to this archive.";
export const historyPeerSaved = "Saved";
export const historyPeerLead =
	"A link that can read and write the archive. A new one starts keeping messages from now on, and doesn’t copy what’s already there.";
export const sessionAccessTitle = "Session access";
export const capabilitySetPlaceholder = "ROOMS-ADMIN-LISTENERS …";
/** Issued archive shares. */
export const archiveSharesTitle = "Issued archive shares";
export const archiveSharesLead = "Revoking one stops it working. A link handed over once isn’t affected.";
export const archiveSharesEmpty = "This archive has shared nothing yet.";
export const archiveSharesReading = "Reading what this archive has shared…";
export const archiveShareRevokeAsk = "Revoke…";
export const archiveShareRevoke = "Revoke";
export const archiveShareRevokeLabel = (share: string) => `Revoke ${share}`;
export const archiveShareRevokeSay =
	"The link stops working for everyone who has it, and the same link can’t be brought back.";
export const archiveShareKeep = "Keep sharing";
/** The operations capability set. */
export const capabilitySetTitle = "Operations links";
export function capabilitySetEditUri(label: string): string {
	return `Edit ${label} link`;
}
export function capabilitySetInclude(label: string): string {
	return `Include ${label}`;
}
export const capabilitySetRetry = "Retry";
export const capabilitySetDiscard = "Discard";
export const capabilitySetSave = "Save changes";
/** Holdings, where the toggles live. The lead separates holding something now
 * from having saved it for next time. */
export const holdingsSharedLead = "Links this shared session has saved so it can use them again.";
export const holdingsLocalLead = "Links this session has saved so it can use them again.";
export const holdingsEditAsText = "Edit links as text";
export const holdingsEditAsControls = "Edit links as controls";

export const botAddRefused = (why: string): string => couldnt("add the bot", why);
export const botForgetRefused = (why: string): string => couldnt("forget one of your bots", why);
