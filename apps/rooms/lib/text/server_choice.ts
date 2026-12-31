// What changes which Rooms server this browser uses: the form for its address,
// and the questions that take the one a link offers and remove the saved one.

/** The server field's hint. A page from a static host has no server of its
 * own to fall back to, so a blank field means none. What a server must allow
 * is said where it matters: by Test, and by the card while it refuses. */
export const settingsServerHint = (served: boolean) =>
	served
		? "Paste another Rooms server’s address, or leave it blank to use the server this page came from."
		: "The whole address, starting with https:// or http://.";
export const settingsServerExample = "https://rooms.example/";
export const serverTest = "Test";
export const serverTestAnswers = "It answers, and hosts a directory.";
/** The same, for an address there is nothing to save about. */
export const serverTestAnswersKept = "It answers. This is the address already in use.";

export const serverOfferTitle = "Use this Rooms server?";
export const serverOfferSay = (host: string, local: boolean) =>
	`This link asks Rooms to use the server at ${host}. People reach this browser through it, and it fetches link previews. Use it only if you started it or trust whoever runs it. Change it later in Settings, under Connection.${
		local
			? " Your browser may first ask to let this page reach a server on your computer or network. Allow it."
			: ""
	}`;
export const serverOfferKeep = "Not now";
export const serverOfferCommit = "Use this server";

export const serverRemoveAct = "Remove saved address…";
export const serverRemoveConfirm = "Remove the saved address?";
/** What removing the chosen server leaves: the page's own server, or none. */
export const serverRemoveSaid = (served: boolean) =>
	served
		? "This page goes back to the server it came from, and reloads."
		: "This page will have no Rooms server, so it reaches only addresses this browser can open on its own, and nobody reaches it. It reloads.";
export const serverRemoveKeep = "Keep it";
export const serverRemoveCommit = "Remove and reload";
