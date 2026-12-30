// What Settings says in code that loads at startup: its title and head, the
// choice of a Rooms server, and the card that takes an access link.
// `settings_panels.ts` holds what the tabs and their cards say, which loads
// with them.

import { browserBlocks } from "./failure.ts";

/** The server field's hint. A page from a static host has no server of its
 * own to fall back to, so a blank field means none. What a server must allow
 * is said where it matters: by Test, and by the card while it refuses. */
export const settingsServerHint = (served: boolean) =>
	served
		? "Paste another Rooms server’s address, or leave it blank to use the server this page came from."
		: "As you would open it in a browser.";
export const settingsServerExample = "https://rooms.example/";
/** The trouble row's source for a link's server offer the page could not read. */
export const settingsServerOffer = "Server offer";
export const settingsServerRefused =
	"A Rooms server address starts with http:// or https://, ends with /, and has no ? or # in it.";
/** What the link field takes: the whole link the server prints, not just
 * the secret name inside it. */
export const capabilityUriLabel = "Link";
export const serverReplyUnavailable = (origin: string) =>
	`Couldn’t read the server’s reply. If it requires sign-in, sign in there, then try again. For a public server, check that it allows ${origin}.`;
export const serverSignIn = "Open server to sign in";
export const serverReplyTimedOut = "The server check timed out. Try again.";
export const serverTestBlocked = (permission: "prompt" | "denied") => `${browserBlocks(permission)}, then test again.`;
export const serverAddressName = "Address";
export const serverTest = "Test";
export const serverTestAnswers = "It answers, and hosts a directory.";
export const serverTestElsewhere =
	"The reply contained no Rooms directory. Check the address, or try again if the server is starting.";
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
