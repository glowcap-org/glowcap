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
/** What stopped this page reading a server, and what to do about it.
 * `open` names the way to the server's own page, where that can help. */
export interface ServerTroubleSaid {
	readonly said: string;
	readonly next: string;
	readonly open?: string;
}
const serverOpen = "Open server";
export const serverSignIn = "Open server to sign in";
export const serverRedirected: ServerTroubleSaid = {
	said: "This server wants you to sign in.",
	next: "Sign in on its own page, then come back and try again. If no sign-in appears, check the address.",
	open: serverSignIn,
};
export const serverHidden = (origin: string): ServerTroubleSaid => ({
	said: "The server answered, but this page can’t read the answer.",
	next: `Open the server to see what it says. If it works there, whoever runs it needs to allow ${origin}.`,
	open: serverOpen,
});
export const serverUnreachable = (host: string): ServerTroubleSaid => ({
	said: `Nothing answered at ${host}.`,
	next: "Check the address, your connection, and that the server is running.",
});
export const serverTimedOut = (host: string): ServerTroubleSaid => ({
	said: `${host} took too long to answer.`,
	next: "It may be starting or turned off. Try again in a moment.",
});
export const serverRefused = (status: number): ServerTroubleSaid =>
	status === 401 || status === 403
		? {
			said: `The server didn’t let this page in (${status}).`,
			next: "Open the server to sign in, or ask whoever runs it for access.",
			open: serverOpen,
		}
		: status >= 500
		? {
			said: `The server has a problem (${status}).`,
			next: "It may still be starting. Try again in a moment.",
		}
		: {
			said: `The server answered with an error (${status}).`,
			next: "Check the address, or open the server to see what it says.",
			open: serverOpen,
		};
export const serverInsecure: ServerTroubleSaid = {
	said: "This browser won’t let a secure page use an http:// address.",
	next: "Use the server’s https:// address.",
};
export const serverElsewhere: ServerTroubleSaid = {
	said: "There’s no Rooms directory at this address.",
	next: "Check the address.",
};
export const serverBlocked = (permission: "prompt" | "denied"): ServerTroubleSaid => {
	const { said, next } = browserBlocks(permission);
	return { said, next: `${next} try again.` };
};
export const serverAddressName = "Address";
export const serverTest = "Test";
export const serverTestAnswers = "It answers, and hosts a directory.";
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
