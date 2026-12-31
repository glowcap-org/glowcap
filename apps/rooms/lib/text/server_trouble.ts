// Why a page could not use a Rooms server, and what to do about it. It loads
// with the panels that show it, never at startup.

import { browserBlocks } from "./failure.ts";

/** What stopped this page reading a server, and what to do about it.
 * `open` names the way to the server's own page, where that can help. */
export interface ServerTroubleSaid {
	readonly said: string;
	readonly next?: string;
	readonly open?: string;
}
export const serverOpen = "Open server";
export const serverRedirected: ServerTroubleSaid = {
	said: "This server wants you to sign in.",
	next: "Open it, sign in there, then come back here. If no sign-in appears, check the address.",
	open: serverOpen,
};
/** A browser says no more than this when a login gateway turns the read away,
 * when the server does not list this page, and when the browser holds the login
 * back from a page on another site. The person can only rule them out in turn. */
export const serverHidden = (origin: string): ServerTroubleSaid => ({
	said: "The server answered, but this page can’t read the answer.",
	next:
		`Check the address, then open it and sign in if it asks. If that doesn’t help, ask whoever runs the server to allow ${origin}. This browser may also not be sending it your login.`,
	open: serverOpen,
});
export const serverUnreachable: ServerTroubleSaid = {
	said: "This page couldn’t reach the server.",
	next:
		"Check the address, your connection, and that the server is running. Opening it shows any problem with its certificate.",
	open: serverOpen,
};
export const serverTimedOut: ServerTroubleSaid = {
	said: "The server took too long to answer.",
	next: "It may still be starting, so try again in a moment. If it stays quiet, check that it’s running.",
};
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
			next: "It may still be starting. Give it a moment.",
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
export const serverBlocked: (permission: "prompt" | "denied") => ServerTroubleSaid = browserBlocks;
