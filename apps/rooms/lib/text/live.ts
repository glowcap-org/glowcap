// What the page says about a live object a line points at, on the quiet line
// under a message, and on the chips and status that say how its session
// stands. Only code that loads on demand imports it, so these words stay off
// the returning page, which says what it needs from `live_parts.ts`. The view
// a line opens speaks from `live_opened.ts`.

import { couldnt } from "./controls.ts";
import type {
	BOT_STATUS_WORDS,
	ENDING_WORDS,
	ENTRY_STATUSES,
	PROGRESS_OPEN_WORDS,
	THREAD_STATUS_WORDS,
} from "../application_data.ts";

export const liveRetry = "Try again";
export const liveUnreachable = "Can’t be reached right now.";
/** Whoever shares it answered, and said no for a reason that may pass. */
export const liveRefused = "Updates were refused for now.";
/** It is shared over a kind of connection this session does not make. */
export const liveUndialed = "This session has no way to connect to it.";
/** What was sent is not something this session reads as the kind the line names. */
export const liveUnread = "This session can’t read what was shared.";
export const livePaused = "Updates are paused.";
export const liveOpenedFallback = "Live record";
/** The opened view as a part of the page that can fail on its own. */
export const liveOpenedPart = "live record";

/** What a button that opens the full record says it opens. The words that
 * say how the work stands describe it. */
export const liveOpenName = (title: string) => `${title}. Opens the full record.`;

export const liveProgressWords: Readonly<
	Record<(typeof PROGRESS_OPEN_WORDS)[number] | (typeof ENDING_WORDS)[number], string>
> = {
	working: "Working",
	waiting: "Waiting for an answer",
	idle: "Running in the background",
	done: "Finished",
	stopped: "Stopped",
	failed: "Failed",
	lost: "Lost contact",
};

export const liveStatusWords: Readonly<Record<(typeof ENTRY_STATUSES)[number], string>> = {
	pending: "Not started",
	active: "In progress",
	done: "Done",
	failed: "Failed",
	declined: "Declined",
};

/** How an agent's thread stands. */
export const liveThreadStatusWords: Readonly<Record<(typeof THREAD_STATUS_WORDS)[number], string>> = {
	open: "Ready",
	closed: "Ended",
	lost: "Lost contact",
	reset: "Agent session history lost",
};
/** How full the agent's context is, as a share of it, where a chip has room
 * for the figure alone. */
export const liveContextShort = (percent: number) => `${percent}%`;
/** What follows that figure where there is room to say what it measures. */
export const liveContextMeasures = " of context used";
/** How full the agent's context is, as a share of it. */
export const liveContextUsed = (percent: number) => `${liveContextShort(percent)}${liveContextMeasures}`;
/** An agent's session, by the bot whose it is and the room it talks in. A
 * direct message is named by the bot alone. */
export const liveSessionTitle = (bot: string, room: string | null) => room == null ? bot : `${bot} in ${room}`;
/** What a screen reader calls the agent sessions beside the conversation's send. */
export const liveSessionsLabel = "Agent sessions";
/** The spoken name of the count at the end of that row: "more" only beside
 * chips it adds to. */
export const liveSessionsMoreName = (count: number, among: boolean) =>
	`${count} ${among ? "more " : ""}agent session${count === 1 ? "" : "s"}. Lists every session.`;
/** Whether the bot is online, stopped, or out of reach. */
export const liveBotStatusWords: Readonly<Record<(typeof BOT_STATUS_WORDS)[number], string>> = {
	open: "Online",
	closed: "Stopped",
	lost: "Lost contact",
};

/** How a command stands, where the words a piece of work shares do not say it. */
export const liveRunning = "Running";
export const liveExited = (code: number) => `Failed with exit code ${code}`;

export const liveStopping = "Stopping…";
/** What the mark that stops a piece of work says it stops. */
export const liveStopName = (title: string) => `Stop: ${title}`;

/** How long a settled step took, from the producer's milliseconds, or null
 * for one that took under a second, which a record does not say. */
export function liveDuration(ms: number): string | null {
	if (ms < 1000) return null;
	const seconds = Math.round(ms / 1000);
	if (seconds < 60) return `${seconds}s`;
	const minutes = Math.floor(seconds / 60);
	if (minutes < 60) return seconds % 60 === 0 ? `${minutes}m` : `${minutes}m ${seconds % 60}s`;
	const hours = Math.floor(minutes / 60);
	return minutes % 60 === 0 ? `${hours}h` : `${hours}h ${minutes % 60}m`;
}

/** How a turn that waits on a question or an approval stands for the reader
 * who can answer it. */
export const liveWaitingOnYou = "Waiting for your answer";
/** The reader holds the asker's nickname and is not the member who asked. */
export const liveWaitingOnOriginalAsker = "The original asker or the bot operator can answer";
/** How a turn waiting on an approval stands for a reader whose copy cannot
 * answer it: only the bot's operator approves. */
export const liveWaitingOnOperator = "Waiting for the bot’s operator";
/** How a turn waiting on a question stands for everyone else, by the names
 * of the members who asked the turn, any of whom can answer it. */
export const liveWaitingOnAskers = (askers: readonly string[]) =>
	`Waiting for ${
		askers.length < 2 ? askers.join("") : `${askers.slice(0, -1).join(", ")} or ${askers.slice(-1).join("")}`
	} to answer`;
export const liveDirectContinuationUnconfirmed = "Couldn’t finish reconnecting to a pending question.";
export const liveDirectContinuationChecking = "Checking for pending questions…";
export const liveDirectContinuationRetrying = "Reconnecting to pending questions…";
export const liveDirectContinuationFound = "Found records for pending questions.";
export const liveDirectContinuationEmpty = "No pending question records found.";
export const liveDirectContinuationLoading = "Loading a recovered turn…";

export const liveAnswerRefused = (why: string): string => couldnt("send your answer to the bot", why);
export const liveDeclineRefused = (why: string): string => couldnt("decline the bot’s question", why);
export const liveStopRefused = (why: string): string => couldnt("stop the bot’s turn", why);
export const liveSettingRefused = (why: string): string => couldnt("change the bot’s setting", why);
export const terminalStopRefused = (why: string): string => couldnt("stop the command", why);
