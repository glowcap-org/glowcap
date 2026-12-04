// A bot behind its operator link, in its own view. The view lists the turns
// the bot has open, oldest first, as plain rows that each open the turn's
// record over the view, or a line saying it has none. Its foot says whether
// the bot runs, so a bot that stopped says so. A turn leaves the list when it
// ends.
import type { Bot } from "../../../../lib/live/bot.ts";
import { liveBotStatusWords } from "../../../../lib/text/live.ts";
import { liveBotIdle, liveBotTurns } from "../../../../lib/text/live_opened.ts";
import type { LiveDrawn } from "../kind.ts";
import { LiveNote } from "../LiveNote.tsx";
import { LiveStatus } from "../LiveStatus.tsx";
import { LinkedTurns } from "../thread/LinkedTurns.tsx";
import { BOT_PROGRESS } from "./BotLine.tsx";

function noRetry() {}

/** The view's foot: whether the bot runs. */
export function BotStatus({ value }: LiveDrawn<Bot>) {
	return (
		<LiveStatus
			progress={BOT_PROGRESS[value.status]}
			said={liveBotStatusWords[value.status]}
			stop={null}
			title={value.name}
		/>
	);
}

export function BotBody({ value, under }: LiveDrawn<Bot>) {
	if (value.turns.length === 0) return <LiveNote note={liveBotIdle} retry={false} onRetry={noRetry} />;
	if (under == null) return null;
	return <LinkedTurns turns={value.turns} under={under} heading={liveBotTurns} />;
}
