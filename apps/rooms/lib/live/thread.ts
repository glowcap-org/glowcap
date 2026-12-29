// The state a follower holds of an agent's thread, as the thread kind writes
// it. Every object is strict because the kind refuses a field it does not
// know, and every word and bound is the kind's own, generated from it. The
// session checks the kind's remaining rules before it hands a copy over, so
// this reads the shape and each field's bound and leaves the rest to it.
import * as z from "zod/mini";
import {
	THREAD_ASKED_BARE_WORDS,
	THREAD_ASKED_TAGGED_WORDS,
	THREAD_MAX_CHOICES,
	THREAD_MAX_COMMANDS,
	THREAD_MAX_DESCRIPTION_BYTES,
	THREAD_MAX_HARNESS_BYTES,
	THREAD_MAX_HINT_BYTES,
	THREAD_MAX_LINES,
	THREAD_MAX_NAME_BYTES,
	THREAD_MAX_SETTINGS,
	THREAD_MAX_TURNS,
	THREAD_STATUS_WORDS,
} from "../application_data.ts";
import { sameName } from "../limits.ts";
import { WORD } from "../room/thread_line.ts";
import { subjectLinkShaped } from "../room/subject.ts";
import { type LineRef, LineRefSchema } from "./line_ref.ts";
import { ControlSchema, LinkedSchema, parseState, text } from "./share.ts";

const Name = text(THREAD_MAX_NAME_BYTES);
/** A count of tokens, which may pass what a 32-bit count holds. */
const Tokens = z.int().check(z.nonnegative());

const ChoiceSchema = z.strictObject({ value: Name, name: Name, group: z.optional(Name) });

/** A setting's value: one of the values it offers, or on or off. */
const ValueSchema = z.union([
	z.strictObject({
		choice: z.strictObject({
			current: Name,
			choices: z.array(ChoiceSchema).check(z.maxLength(THREAD_MAX_CHOICES)),
		}),
	}),
	z.strictObject({ toggle: z.boolean() }),
]);

const SettingSchema = z.strictObject({ id: Name, name: Name, value: ValueSchema });

const CommandSchema = z.strictObject({
	name: Name,
	description: text(THREAD_MAX_DESCRIPTION_BYTES),
	hint: z.optional(text(THREAD_MAX_HINT_BYTES)),
});

/** The words the kind tags with a payload. The schema below builds the one
 * payload it knows, so a list that names another word stops this compiling. */
const [LINES] = THREAD_ASKED_TAGGED_WORDS satisfies readonly ["lines"];

/** Where the ask that began a turn came from: a bare word, or the lines in the
 * conversation that asked it, in the order they were said. A tagged word is
 * never a bare word, as Rust's `Asked::Lines` decodes. */
const AskedSchema = z.union([
	z.enum(THREAD_ASKED_BARE_WORDS),
	z.strictObject({
		[LINES]: z.strictObject({ lines: z.array(LineRefSchema).check(z.maxLength(THREAD_MAX_LINES)) }),
	}),
]);

/** The names without a repeat, each in the spelling it was first heard in. */
export function distinctNames(names: Iterable<string>): string[] {
	const heard: string[] = [];
	for (const name of names) if (!heard.some((held) => sameName(held, name))) heard.push(name);
	return heard;
}

/** One turn a thread lists: its transcript, where its ask came from as a
 * word, the members whose lines asked it in the order they first spoke, and
 * the agent's own line that links it when it posted one. */
const TurnSchema = z.pipe(
	z.strictObject({
		transcript: LinkedSchema,
		asked: AskedSchema,
		line: z.optional(LineRefSchema),
		act_link: z.optional(z.custom<string>((link) => typeof link === "string" && subjectLinkShaped(link))),
	}).check(z.refine((turn) => turn.act_link == null || turn.line != null)),
	z.transform(({ transcript, asked, line, act_link }): Turn => {
		const lines = typeof asked === "string" ? [] : asked.lines.lines;
		return {
			transcript,
			asked: typeof asked === "string" ? asked : LINES,
			asks: lines,
			askers: distinctNames(lines.map((ask) => ask.from)),
			line,
			actLink: act_link,
		};
	}),
);
type Turn = {
	transcript: z.infer<typeof LinkedSchema>;
	asked: (typeof THREAD_ASKED_BARE_WORDS)[number] | (typeof THREAD_ASKED_TAGGED_WORDS)[number];
	/** The lines that asked it, in the order they were said. */
	asks: readonly LineRef[];
	/** The senders of the lines, each once, in the order they first spoke. */
	askers: readonly string[];
	line: LineRef | undefined;
	actLink: string | undefined;
};

/** The turn's published line and the exact public share it carried. */
export type TurnPlace = Pick<Turn, "line" | "actLink">;

/** A thread's state. */
export const ThreadSchema = z.strictObject({
	harness: text(THREAD_MAX_HARNESS_BYTES),
	/** A direct-message agent waiting for the reader to explicitly prepare it. */
	setup: z.optional(z.boolean()),
	shared_settings: z.optional(z.boolean()),
	settings: z.array(SettingSchema).check(z.maxLength(THREAD_MAX_SETTINGS)),
	context: z.nullable(z.strictObject({ used: Tokens, size: Tokens })),
	commands: z.array(CommandSchema).check(z.maxLength(THREAD_MAX_COMMANDS)),
	/** The turns it ran, newest last, each a link to its transcript and where its ask came from. */
	turns: z.array(TurnSchema).check(z.maxLength(THREAD_MAX_TURNS)),
	status: z.enum(THREAD_STATUS_WORDS),
	control: z.nullable(ControlSchema),
	/** The room thread word the thread answers in, or null in a direct conversation. */
	word: z.nullable(z.string().check(z.regex(WORD))),
}).check(z.refine((thread) =>
	!thread.setup || (
		thread.status === "open" && thread.word == null && thread.settings.length === 0 && thread.turns.length === 0
	)
));

export type Thread = z.infer<typeof ThreadSchema>;
export type ThreadTurn = z.infer<typeof TurnSchema>;
export type ThreadSetting = z.infer<typeof SettingSchema>;
export type ThreadContext = NonNullable<Thread["context"]>;

/** The thread `state` holds, or null when it holds none. */
export function parseThread(state: string): Thread | null {
	return parseState(ThreadSchema, state);
}
