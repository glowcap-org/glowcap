// The screen a person meets after something went wrong mid-change.
//
// The reader has just had a crash and has a decision to make. The decision is
// small: something you started may or may not have gone through, Rooms cannot
// check, so either say it did or drop it. The sentences here say that.

export function recoveryTitle(count: number): string {
	return count === 1 ? "Unfinished change" : "Unfinished changes";
}

export const recoveryReading = "Reading…";
export function recoveryLead(count: number): string {
	if (count === 0) return "There are no unfinished changes to review.";
	return count === 1
		? "Something you started didn’t finish. Its row says where it stands."
		: "Some things you started didn’t finish. Each row says where it stands.";
}

export const recoveryKeep = "Go back";

/** Where an unfinished operation stands, as a chip. */
export const recoveryStatus: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Waiting for a reply",
	committed: "Went through",
	unknown: "Outcome unknown",
	unsent: "Not sent",
	saving: "Went through",
	working: "In progress",
};
/** What the act on a row does, said under its name. */
export const recoveryRowHint: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Pick it back up to keep waiting for it.",
	committed: "Finish to keep what it returned in this session.",
	unknown: "Pick it back up to resume waiting for the original reply.",
	unsent: "It never left this session.",
	saving: "It’s saved in the session. Finish to show it here.",
	working: "Rooms is still working on this one. It waits here in case it stops.",
};
export const recoveryPickUp = "Pick back up";
export const recoveryLetGoAsk = "Let go…";
export const recoveryLetGo = "Let go";
export const recoveryLetGoLabel = "Let this go?";
/** What letting a row go costs, by where it stands. Nothing here is undone. */
export const recoveryLetGoSay: Record<"committed" | "unknown" | "unsent" | "saving", string> = {
	unknown:
		"Rooms stops asking and won’t send it again. If it already went through, it stays done, and Rooms won’t find out.",
	committed:
		"It went through, but what it returned won’t be kept in this session. A room, link, or access it made won’t be held here.",
	saving:
		"It went through and stays saved in the session. Rooms stops trying to show it here until the page next reads the session.",
	unsent: "It never went out. Rooms forgets it.",
};
/** Added for a send: where its words still are. */
export const recoveryLetGoSend = "Its words stay in the conversation, marked not confirmed.";
/** The same act when this page shows no message for the send, as after a
 * reload. */
export const recoveryLetGoSendUnshown = "Its words are not on this page. If it did not go through, write them again.";
/** The acts on every ticked change, in full. */
export function recoveryLetGoOf(count: number): string {
	return count === 1 ? "Let go of 1 change" : `Let go of ${count} changes`;
}
export function recoveryPickUpAll(count: number): string {
	return count === 1 ? "Pick 1 change back up" : `Pick ${count} changes back up`;
}
export function recoveryFinishAll(count: number): string {
	return count === 1 ? "Finish 1 change" : `Finish ${count} changes`;
}
/** What letting several go costs, by where they stand. */
export const recoveryLetGoMany: Record<keyof typeof recoveryLetGoSay, (count: number) => string> = {
	unknown: (count) =>
		count === 1
			? "1 has an unknown outcome. Rooms stops asking and won’t send it again. If it already went through, it stays done, and Rooms won’t find out."
			: `${count} have unknown outcomes. Rooms stops asking and won’t send them again. Any that already went through stay done, and Rooms won’t find out.`,
	committed: (count) =>
		count === 1
			? "1 went through, but what it returned won’t be kept in this session. A room, link, or access it made won’t be held here."
			: `${count} went through, but what they returned won’t be kept in this session. Rooms, links, or access they made won’t be held here.`,
	saving: (count) =>
		count === 1
			? "1 went through and stays saved in the session. Rooms stops trying to show it here until the page next reads the session."
			: `${count} went through and stay saved in the session. Rooms stops trying to show them here until the page next reads the session.`,
	unsent: (count) =>
		count === 1 ? "1 never went out. Rooms forgets it." : `${count} never went out. Rooms forgets them.`,
};
/** Added when some of them are sends, for the ones this page shows a message
 * for and the ones it does not. */
export const recoveryLetGoSends = "Messages still in a conversation keep their words, marked not confirmed.";
export const recoveryLetGoSendsUnshown =
	"The words of some messages are not on this page. If they did not go through, write them again.";
/** Said when some ticked changes can only be picked up. */
export function recoveryLetGoRest(count: number): string {
	return count === 1
		? "1 you selected stays, because it can only be picked back up."
		: `${count} you selected stay, because they can only be picked back up.`;
}
export const recoveryFinish = "Finish";
/** Names a change an act on the card ended, with what became of it. */
export const recoveryEnded = (subject: string, outcome: string): string => `${subject}: ${outcome}`;
export const recoveryRetryUpdates = "Retry updates";
export const recoveryUpdatesStopped = (why: string): string =>
	`This list may be out of date because updates from the session stopped: ${why}`;

/** The whole of a send's words when its name on the card cut them short, so
 * a reader with no message for it on the page can still copy them. */
export function recoveryWords(name: string, args: readonly string[]): string | null {
	const text = name === "say" ? args[1] ?? "" : "";
	return text.length > 40 ? text : null;
}

/** One retained operation in the reader's terms, from its original request. */
export function recoverySubject(
	name: string,
	args: readonly string[],
	conversation: (id: string) => string | null,
): string {
	const where = (id: string | undefined) => (id == null ? null : conversation(id));
	const quote = (text: string) => (text.length > 40 ? `“${text.slice(0, 39).trimEnd()}…”` : `“${text}”`);
	const inPlace = (text: string, id: string | undefined) => {
		const place = where(id);
		return place == null ? text : `${text} in ${place}`;
	};
	switch (name) {
		case "say":
			// A request to an agent is a message with no words of its own.
			if ((args[1] ?? "") === "" && (args[4] ?? "") !== "") return inPlace("Sending an agent a request", args[0]);
			return inPlace(`Sending ${quote(args[1] ?? "")}`, args[0]);
		case "upload":
		case "sendFiles":
			return inPlace("Sending files", args[0]);
		case "editLine":
		case "refileLine":
			return inPlace("Changing a message", args[0]);
		case "withdrawLine":
			return inPlace("Taking back a message", args[0]);
		case "setRoomSubject":
			return inPlace("Changing the subject", args[0]);
		case "kickRoomMember":
			return inPlace(`Asking ${args[1] ?? "someone"} to leave`, args[0]);
		case "setManagedRoomPolicy":
			return inPlace("Changing room settings", args[0]);
		case "openManagedRoom":
			return `Creating ${args[1] ?? "a room"}`;
		case "startDirect":
			return `Starting a conversation with ${args[1] ?? "someone"}`;
		case "acceptInvitation":
			return "Accepting an invitation";
		case "ensureRoomLink":
			return inPlace("Making a room link", args[0]);
		case "issueRoomModerator":
			return inPlace("Making a moderator link", args[0]);
		case "publishPeeredRoom":
			return `Listing ${args[1] ?? "a room"}`;
		default:
			return "An earlier change";
	}
}

export const recoveryOperationDetails = "Operation details";

/** The list could not be read while the link is being replaced. The rows
 * stay, and the list reads again on its own once a link is back. */
export const recoveryListAway =
	"Rooms is reconnecting to this session, so the rest of its unfinished changes can’t be read yet. They show here once it is back.";

/** The full list could not be read, so the list below is only what this tab
 * still holds and the count in the lead would be a guess. */
export function recoveryListUnread(failure: string): string {
	return `Rooms couldn’t read the rest of this session’s unfinished changes. ${failure}`;
}
