// What the Connection tab, its server card, the server dialog and setup's
// server line say, and why a link to this browser needs a server. It loads with
// whichever a person opens first.
// `session_settings.ts` has the Session tab, `holdings.ts` the Holdings tab, and
// `settings.ts` what is drawn before a tab is open.
//
// Mostly operator-adjacent, so these stay precise. The subject is whoever is
// reading, not the machinery.

import { serverNeedAddress, serverNeedDm } from "./session.ts";

export const serverNeedLink = "A link to this browser works through its Rooms server.";

/** The Rooms server line under the session choices. It is how this browser is
 * reached, so setup names it before anything opens. */
export const sessionServerName = "Rooms server";
export const sessionServerNone = "None yet. You need one to reach some addresses and to share links to this browser.";
export const sessionServerChoose = "Choose…";
/** What a Rooms server is, said once and composed into every dialog that
 * asks for one. */
export const serverModel =
	"A Rooms server is how this browser reaches addresses it can’t open on its own, and how people reach it.";
/** The server dialog over setup. Nothing has opened, so saving keeps the
 * choice in place. Opened by Attach, it says why, and saving attaches. */
export const sessionServerLead = `${serverModel} Test its address, then save it.`;
export const sessionServerAttachLead = `${serverNeedAddress} Test a server’s address, and saving it attaches.`;
export const sessionServerSave = "Save";
export const sessionServerSaveAttach = "Save and attach";

export const settingsCopyDirectory = "Copy the directory address";
export const settingsCopyServer = "Copy the server address";
export const settingsShareDirectory = "Lets anyone join this server’s rooms by name.";
export const settingsRelayAway = (host: string) =>
	`People can’t reach this browser through ${host} right now. Rooms keeps trying.`;
/** Added when what answers there is no Rooms directory, which a wrong address
 * and a server with no directory both look like. */
export const settingsRelayAwayCheck = "If this doesn’t clear up, check the address.";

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
export const serverNoDirectory = "None";
export const serverDirectoryUnread = "The server hasn’t said which directory it serves.";
export const serverChange = "Change server";
export const serverChangeLead = `${serverModel} Saving reloads this window, so test the address first.`;
/** The card's one row, and the dialog it opens: change the address, or
 * remove the one this browser saved. */
export const serverAddressRow = "Server address";
export const serverManageAct = "Manage…";
export const serverManage = "Manage server address";
export const serverChangeAct = "Change…";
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
export const settingsHomeServerName = "Your Rooms server’s directory";
export const settingsHomeUseServer = "Make it home";
export const settingsHomeOption = (name: string, away: boolean): string => away ? `${name} (not connected)` : name;
export const settingsHomeHintEmpty =
	"Join a directory, then choose it here, so a room you join without an address opens there.";
export const dmConnectionTitle = "Direct message connection";
