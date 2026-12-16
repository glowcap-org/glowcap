// The names the page gives an unfinished change's standing and the card's acts
// before the card that lists such changes loads (`recovery.ts`): its rows'
// chips, the line naming a change the card ended, and the acts other words
// point the reader to.

/** Where an unfinished operation stands, as a chip. */
export const recoveryStatus: Record<"pending" | "committed" | "unknown" | "unsent" | "saving" | "working", string> = {
	pending: "Waiting for a reply",
	committed: "Went through",
	unknown: "Outcome unknown",
	unsent: "Not sent",
	saving: "Went through",
	working: "In progress",
};

/** Names a change an act on the card ended, with what became of it. */
export const recoveryEnded = (subject: string, outcome: string): string => `${subject}: ${outcome}`;

/** The act that ends a change that went through, keeping what it returned. */
export const recoveryFinish = "Finish";
/** The act that asks before letting a change go. */
export const recoveryLetGoAsk = "Let go…";
