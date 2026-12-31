// A bot as its operator's row in Settings draws it, as the one status unit
// every view draws (`LiveWork.tsx`): its mark, its name, and whether it runs. The row opens the bot's own view (`BotBody.tsx`).
import type { Bot } from "../../../../lib/live/bot.ts";
import { liveBotStatusWords } from "../../../../lib/text/live.ts";
import type { LiveDrawn } from "../kind.ts";
import { ClampLabel } from "../../controls/Clamp.tsx";
import { LiveWork } from "../LiveWork.tsx";
import type { ProgressWord } from "../Marks.tsx";

/** How a bot stands, on the marks every piece of work shares. A running bot
 * waits for its next turn, so its mark says more is to come. */
export const BOT_PROGRESS: Readonly<Record<Bot["status"], ProgressWord>> = {
	open: "idle",
	closed: "done",
	lost: "lost",
};

export function BotLine({ value }: LiveDrawn<Bot>) {
	const word = BOT_PROGRESS[value.status];
	return (
		<div className="live-body" data-progress={word}>
			<div className="live-head">
				<LiveWork progress={word} said={liveBotStatusWords[value.status]} stop={null} title={value.name}>
					<ClampLabel as="strong" className="live-title">{value.name}</ClampLabel>
				</LiveWork>
			</div>
		</div>
	);
}
