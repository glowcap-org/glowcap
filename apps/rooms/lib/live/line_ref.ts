// A reference to one line a member said, as a live object holds it: who said
// it, the id that names it in its conversation, and when. The shape and its
// bounds are the application's own `LineRef`, which refuses what this schema
// leaves open: an empty sender.
import * as z from "zod/mini";
import { isRoomAuthor } from "../room/author.ts";
import { MAX_NICK } from "../generated/application_data.ts";
import { Moment, text } from "./share.ts";

export const LineRefSchema = z.strictObject({
	/** The room's line id in a room, and the author's own number in a direct
	 * conversation. */
	id: z.int().check(z.positive()),
	/** The nick of the member who said the line. */
	from: text(MAX_NICK),
	/** When the line was said, in milliseconds. */
	at: Moment,
	author: z.optional(z.custom<string>(isRoomAuthor)),
});

export type LineRef = z.infer<typeof LineRefSchema>;
