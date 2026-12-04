// The bot's row in the table of kinds, as its operator's row in Settings
// draws it. A bot stands only behind its operator link, so no conversation's
// line links one, and it gives a line no words. Its view loads with the
// opened view (`opened.ts`).
import { type Bot, parseBot } from "../../../../lib/live/bot.ts";
import { liveBotStatusWords } from "../../../../lib/text/live.ts";
import { defineLineKind, type LineParts } from "../kind.ts";
import { BOT_PROGRESS, BotLine } from "./BotLine.tsx";

export const botLine: LineParts<Bot> = {
	parse: parseBot,
	title: (bot) => bot.name,
	icon: "session",
	stands: (bot) => liveBotStatusWords[bot.status],
	progress: (bot) => BOT_PROGRESS[bot.status],
	Line: BotLine,
	words: () => null,
};

export const botKind = defineLineKind(botLine);
