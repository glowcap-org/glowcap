// What Settings says in code that loads at startup: its title and head, the
// choice of a Rooms server, and the card that takes an access link.
// `settings_panels.ts` holds what the tabs and their cards say, which loads
// with them.

/** The trouble row's source for a link's server offer the page could not read. */
export const settingsServerOffer = "Server offer";
export const settingsServerRefused =
	"Enter a whole address, starting with https:// or http://. If it has a path, end it with /, and leave out any ? or #.";
/** What the link field takes: the whole link the server prints, not just
 * the secret name inside it. */
export const capabilityUriLabel = "Link";
export const serverAddressName = "Address";
export const operationsTitle = "Operations";
export const settingsTitle = "Settings";
export const operationsLoadingNoun = "operations";
export const settingsConnectionTab = "Connection";

/** The title row every card shares: the theme and the notification bell. */
export const themeToLight = "Switch to light";
export const themeToDark = "Switch to dark";
export const notifyChanging = "Changing mention notifications";
export const notifyToggle = "Toggle mention notifications";
export const notifyOnMention = "Notify me when I’m mentioned";
export const notifyBlocked =
	"Notifications are on here, but this browser is blocking them. Allow notifications for this site in the browser’s settings.";
export const capabilitySetUriRefused = "Enter the complete link the server printed.";
export function capabilitySetMintedSaid(flag: string): string {
	return `The server prints this link when started with ${flag}. Paste all of it here. Anyone who has it has the same access, so keep it private.`;
}
export const capabilitySetSaveTo = "Save";
