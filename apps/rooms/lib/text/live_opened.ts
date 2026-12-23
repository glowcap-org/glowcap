// What the view a live line opens says: an agent's session and its turns, a
// bot's open turns, a command's terminal, and a record's steps. Only code that
// loads on demand imports it, so these words stay off the returning page. The
// line's own words are in `live.ts`.

export const liveRecordUnavailable = "Live record unavailable";
export const liveGone = "Rooms no longer has a copy of this record to show.";
/** The name a screen reader hears before a setting's chosen value. */
export const liveSettingNamed = (name: string) => `${name}: `;
/** A setting that is on or off, by its name. */
export const liveSettingOn = (name: string) => `${name} on`;
export const liveSettingOff = (name: string) => `${name} off`;
export const liveSettingChange = "Agent setting";
export const liveSharedSettings = "This bot shares memory and settings across chats. It may mention DMs in a room.";
export const liveSessionSetup = "Set up session";
export const liveSessionPrepare = "Load settings";
export const liveSessionPrepareNotice = "Opens the session without sending your draft.";
export const liveSessionUnconfirmed = "The bot hasn’t confirmed setup. Your draft is still here. Try again.";
export const liveSessionPreparing = "Loading settings";
export const liveSessionSettingsUnavailable = "The agent hasn’t reported any settings.";
export const liveSettingUnconfirmed =
	"The bot hasn’t confirmed this change. Check the current setting before trying again.";
export const liveThreadReset = (inRoom: boolean) =>
	inRoom
		? "Mention the bot in the room with the details it needs, or include your task handle if you saved one."
		: "Send the bot a new message with the details it needs, or include your task handle if you saved one.";
/** How full the agent's context is in tokens, which a pointer over it shows. */
export const liveContextTokens = (used: number, size: number) =>
	`${used.toLocaleString("en-US")} of ${size.toLocaleString("en-US")} tokens`;
/** What a screen reader calls what an agent's session view scrolls. */
export const liveThreadLabel = "Session";
/** Under a line that asked a turn in an agent's session, where it was said:
 * in the room's own conversation, which every member reads, or in the session
 * alone. In a DM the mark distinguishes its composer from the session's. */
export const liveAskedInRoom = (room: string) => `Asked in ${room}`;
export const liveAskedHere = (room: string) => `Asked here, not in ${room}`;
export const liveAskedDirect = "Asked in your conversation";
export const liveAskedDirectSession = "Asked in this session";
/** Under the line a turn the agent's schedule began ended on, since no one asked it. */
export const liveAskedSchedule = "Scheduled check-in";
/** Said in a session's lines before anything asked it. */
export const liveThreadNoTurns = "Nothing asked yet.";
export const liveThreadConversationUnavailable =
	"To read or send messages, open this session from its room or direct message.";
export const liveThreadTurns = "Session turns";
/** Stands for the words of an ask that was files alone. */
export const liveAskedFiles = "Files only";
export const liveYouAsked = "You asked";
/** Said after that while the reader can ask, naming who will read the ask. */
export const liveThreadAskHere = (room: string | null) =>
	room == null ? "Asking here posts in your conversation." : `Asking here posts in this session, not in ${room}.`;
/** In place of the composer once the session ended or lost contact: where to ask again. */
export const liveComposeEnded = (bot: string, room: string | null) =>
	room == null ? `To ask ${bot} again, write to them in your conversation.` : `To ask ${bot} again, post in ${room}.`;
/** The label beside one turn in an agent's session. */
export const liveTurnLabel = "turn";
/** The heading over the turns a bot has open. */
export const liveBotTurns = "Open turns";
/** What a screen reader calls what a bot's view scrolls. */
export const liveBotLabel = "Open turns";
/** Said in a bot's view while it has no turn open. */
export const liveBotIdle = "No turn is open. Each turn the bot starts appears here until it ends.";

/** Said in place of a command's output. */
export const liveOutputWithheld = "Output is not shared.";
export const liveOutputGone = "Earlier output is no longer kept.";
export const liveOutputNotYet = "Nothing printed yet.";
export const liveOutputCleared = "The command cleared its screen.";
export const liveOutputNone = "Nothing was printed.";
/** What a screen reader calls the rows a command printed. */
export const liveTerminalOutput = "Command output";

/** What a command's terminal says it is while a reader may type into it. */
export const liveTypeName = (title: string) => `Type into: ${title}`;

/** Under a turn's title cut short of the ask, once it shows whole: where
 * the whole ask is, or that the record no longer keeps it. */
export const liveAskNotKept = "The record no longer keeps the whole ask.";
/** Said above the whole record, when some of it is gone. */
export const liveEarlierGone = (count: number) =>
	count === 1 ? "1 earlier step is no longer kept." : `${count} earlier steps are no longer kept.`;

/** Said once under a record's title when its steps reach this reader as an
 * outline: the agent's prose shows, and what a tool read or printed does not. */
export const liveDetailsWithheld =
	"This bot shares an outline of each step. Its operator keeps file contents and command output private.";
export const liveTrimmed = "This step was too long to keep.";
export const liveAskWaiting = "Waiting for an answer.";
export const liveAnswerLabel = "Response sent";
/** At a session's foot, beside the words that say its turn waits on this
 * reader. It opens that turn's record, where its request is answered. */
export const liveAnswerOpen = "Answer";
export const liveChoicesLabel = "Choices";
/** What a screen reader calls the field a request is answered in by writing. */
export const liveAnswerField = "Your answer";
/** Before an answer still being written, while the view can't show its field. */
export const liveAnswerUnsent = "Your unsent answer";
export const liveAnswerSend = "Send";
export const liveAnswerUnconfirmed = "The bot hasn’t confirmed sending your answer.";
export const liveAnswerSendUnconfirmed = "The bot couldn’t confirm sending the response.";
export const liveStopUnconfirmed = "The bot hasn’t confirmed that it stopped.";
/** Answers a request with no, which the agent takes as a refusal. */
export const liveDecline = "Decline";
export const liveChildNamed = (word: string) => `A ${word} is linked here.`;
/** What a screen reader calls the foot's list of what still runs beneath the work. */
export const liveStillRunning = "Still running";
export const liveDiffLabel = "Change to a file";
/** Under a finished tool use that gave nothing back. */
export const liveNoOutput = "No output.";
/** What a screen reader calls a record's steps. */
export const liveStepsLabel = "Steps";

/** The control that returns a reader who scrolled up to the newest content,
 * and what it says it does. */
export const liveLatest = "Latest";
export const liveJumpToLatest = "Jump to the latest";
/** The field in an agent's session, which posts to the agent, and says a slash
 * lists the agent's commands when it offers some. */
export const liveMessageAgent = (agent: string, commands: boolean) =>
	`Message ${agent}${commands ? ", or type / for its commands" : ""}`;
