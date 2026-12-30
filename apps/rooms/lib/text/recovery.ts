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

/** Where an unfinished operation stands, as a chip. */
export const recoveryStatus: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Waiting for a reply",
	committed: "Went through",
	unknown: "Outcome unknown",
	unsent: "Not sent",
	saving: "Went through",
	working: "In progress",
};
/** The acts on a change that a refusal elsewhere points to by name. */
export const recoveryLetGoAsk = "Let go…";
export const recoveryFinish = "Finish";
/** Names a change an act on the card ended, with what became of it. */
export const recoveryEnded = (subject: string, outcome: string): string => `${subject}: ${outcome}`;
export const recoveryRetryUpdates = "Retry updates";
export const recoveryUpdatesStopped = (why: string): string =>
	`This list may be out of date because updates from the session stopped: ${why}`;

/** The list could not be read while the link is being replaced. The rows
 * stay, and the list reads again on its own once a link is back. */
export const recoveryListAway =
	"Rooms is reconnecting to this session, so the rest of its unfinished changes can’t be read yet. They show here once it is back.";

/** The full list could not be read, so the list below is only what this tab
 * still holds and the count in the lead would be a guess. */
export function recoveryListUnread(failure: string): string {
	return `Rooms couldn’t read the rest of this session’s unfinished changes. ${failure}`;
}
