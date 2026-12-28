// What the Session and Connection tabs say, and the server cards they open. It
// loads with the tab or card that draws it. `holdings.ts` has the Holdings tab
// and `settings.ts` holds what is drawn before a tab is open.
//
// Mostly operator-adjacent, so these stay precise. The subject is whoever is
// reading, not the machinery.

import { browserBlocks } from "./failure.ts";
import { serverModel, serverNeedDm } from "./session.ts";

export const settingsCopyDirectory = "Copy the directory address";
export const settingsCopyServer = "Copy the server address";
export const settingsShareDirectory = "Lets anyone join this server’s rooms by name.";
/** The Rooms server this browser is reached through, chosen on this device. */
export const serverOfferTitle = "Use this Rooms server?";
export const serverOfferSay = (host: string, local: boolean) =>
	`This link asks Rooms to use the server at ${host}. People reach this browser through it, and it fetches link previews. Use it only if you started it or trust whoever runs it. Change it later in Settings, under Connection.${
		local
			? " Your browser may first ask to let this page reach a server on your computer or network. Allow it."
			: ""
	}`;
export const serverOfferKeep = "Not now";
export const serverOfferCommit = "Use this server";
export const settingsRelayAway = (host: string) =>
	`People can’t reach this browser through ${host} right now. Rooms keeps trying.`;

/** How other people's direct lines reach this browser. Every route is
 * encrypted end to end, so the choice is about the path and who can start a
 * line, not about who can read it. The radios are only drawn with a Rooms
 * server, since without one browser to browser is the one route the page
 * has. Fastest is the default, and the mark beside it says so. */
export const settingsDmFastestLabel = "Fastest";
export const settingsDmDefault = "Default";
export const settingsDmFastestSaid =
	"Tries both routes at once and uses the first that opens, often the server. Someone on another app can write to you first.";
export const settingsDmDirectLabel = "Browser to browser";
export const settingsDmDirectSaid =
	"Tries a direct route first and uses the server only if none opens. Someone on another app can reply only after you write first.";
export const settingsDmRelayLabel = "Through the server";
export const settingsDmRelaySaid = "Always through the server. Someone on another app can write to you first.";
export const settingsDmEncrypted = "Every route is encrypted end to end.";
/** The page with no Rooms server: the one route it has, and what a server adds. */
export const settingsDmNoServer =
	"With no Rooms server, direct messages go browser to browser. Adding a server above gives them a second route and lets someone on another app write to you first.";
/** The saved choice is shown as it is while the page has no Rooms server,
 * with one act that moves to the default. */
export const settingsDmRelayNeedsServer = `${serverNeedDm} This page has none.`;
export const settingsDmUseFastest = "Switch to Fastest";
export const settingsDmReload = "Saving reloads this window.";

export const sessionShareLabel = "Share this session";
export const sessionShareLinkCopy = "Copy the link to this session";
export const sessionLocalCopyLabel = "Continue with a local session copy";
export const sessionLeaveLabel = "Leave current Rooms session";
export const sessionCapabilityLabel = "Session link";
export const sessionShareSay =
	"You get a link to this session that opens it anywhere, including from a different Rooms page. Close or reload this page and sharing ends for everyone holding it.";
export const sessionGoLocalSay =
	"You work from a copy of the rooms and settings, and the shared session keeps running with your name. Rooms here are read-only until you join under a name of your own. Coming back needs the link again.";
export const sessionKeepLocal = "Keep it local";
export const sessionStayAttached = "Stay attached";
export const sessionContinueLocally = "Continue locally";
export const sessionStateFile = "State file";

/** The Connection tab's headings. Its sentences are the share and direct
 * message entries above. */
export const reachServerTitle = "Rooms server";
export const serverFactDirectory = "Directory";
export const serverFromPage = "The server this page came from";
export const serverChosenHere = "Chosen on this browser";
export const serverConnected = "Connected";
export const serverConnecting = "Connecting";
export const serverNotConnected = "Not connected";
export const serverBlockedByBrowser = "Blocked by this browser";
export const serverAwayBlocked = (permission: "prompt" | "denied") =>
	`${browserBlocks(permission)}, then Rooms connects.`;
export const serverNoDirectory = "None";
export const serverDirectoryUnread = "The server hasn’t said which directory it serves.";
export const serverChange = "Change server";
export const serverChangeLead = `${serverModel} Saving reloads this window, so test the address first.`;
export const serverChangeName = "Another server";
export const serverChangeAct = "Change…";
export const serverRemoveName = "Remove from this browser";
export const serverRemoveAct = "Remove…";
export const serverRemoveConfirm = "Remove this server?";
/** What removing the chosen server leaves: the page's own server, or none. */
export const serverRemoveSaid = (served: boolean) =>
	served
		? "This page goes back to the server it came from, and reloads."
		: "This page will have no Rooms server, so it reaches only addresses this browser can open on its own, and nobody reaches it. It reloads.";
export const serverRemoveKeep = "Keep it";
export const serverRemoveCommit = "Remove and reload";
export const serverNoneTitle = "No Rooms server";
export const serverNone = serverModel;
export const reachAboutDirectory = "About…";
/** The home directory choice. A room joined with no directory address opens in it. */
export const settingsHomeLabel = "Home directory";
export const settingsHomeChoice = "Directory";
export const settingsHomeAbout = "This directory";
export const settingsHomeNone = "None";
export const settingsHomeHint = "A room you join without a directory address opens here.";
export const settingsHomeAway =
	"Your home directory isn’t connected. Rooms keeps trying, and a room you join without an address waits for it.";
export const settingsHomeServerName = "This server’s directory";
export const settingsHomeUseServer = "Make it home";
export const settingsHomeOption = (name: string, away: boolean): string => away ? `${name} (not connected)` : name;
export const settingsHomeHintEmpty =
	"Join a directory, then choose it here, so a room you join without an address opens there.";
export const dmConnectionTitle = "Direct message connection";

export const sessionStateSaved = (file: string) => `Saved ${file}.`;
