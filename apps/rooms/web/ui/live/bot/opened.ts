// The bot's row in the table of kinds the opened view draws: the turns it has
// open, each opening its record at full detail, where the operator answers
// its questions and approvals.
import { liveBotLabel } from "../../../../lib/text/live_opened.ts";
import { defineKind } from "../kind.ts";
import { BotBody, BotStatus } from "./BotBody.tsx";
import { botLine } from "./kind.ts";

export const botOpened = defineKind(botLine, { label: liveBotLabel, Body: BotBody, Status: BotStatus });
