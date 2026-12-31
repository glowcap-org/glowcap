// What the Holdings tab says: the links this session holds and the
// archives it shares. It loads with the parts that draw it.

import { couldnt } from "./controls.ts";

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

/** What the link field takes: the whole link the server prints, not just
 * the secret name inside it. */
export const capabilityUriLabel = "Link";
export const capabilitySetUriRefused = "Enter the complete link the server printed.";
export function capabilitySetMintedSaid(flag: string): string {
	return `The server prints this link when started with ${flag}. Paste all of it here. Anyone who has it has the same access, so keep it private.`;
}
export const capabilitySetSaveTo = "Save";
