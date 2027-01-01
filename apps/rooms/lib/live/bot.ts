// The state a follower holds of a bot through its operator link, as the bot
// kind writes it: its name and the turns it has open. Every object is strict
// because the kind refuses a field it does not know, and every word and bound
// is the kind's own, generated from it.
import * as z from "zod/mini";
import { BOT_MAX_NAME_BYTES, BOT_MAX_TURNS, BOT_STATUS_WORDS } from "../generated/application_data.ts";
import { LinkedSchema, parseState, text } from "./share.ts";

/** A bot's state. */
const BotSchema = z.strictObject({
	name: text(BOT_MAX_NAME_BYTES),
	/** The turns it has open, oldest first, each a link to its transcript. */
	turns: z.array(LinkedSchema).check(z.maxLength(BOT_MAX_TURNS)),
	status: z.enum(BOT_STATUS_WORDS),
});

export type Bot = z.infer<typeof BotSchema>;

/** The bot `state` holds, or null when it holds none. */
export function parseBot(state: string): Bot | null {
	return parseState(BotSchema, state);
}
