// The state a follower holds of a transcript, as the transcript kind writes
// it. Every object is strict because the kind refuses a field it does not
// know, and every word and bound is the kind's own, generated from it. The
// session checks the kind's remaining rules before it hands a copy over, so
// this reads the shape and each field's bound and leaves the rest to it.
import * as z from "zod/mini";
import {
	ENDING_WORDS,
	ENTRY_STATUSES,
	ENTRY_VOICES,
	ITEM_STATES,
	PROGRESS_CLOSED_WORD,
	PROGRESS_OPEN_WORDS,
	TRANSCRIPT_MAX_ANSWER_BYTES,
	TRANSCRIPT_MAX_BODY_BYTES,
	TRANSCRIPT_MAX_CHOICES,
	TRANSCRIPT_MAX_ENTRIES,
	TRANSCRIPT_MAX_ITEMS,
	TRANSCRIPT_MAX_PATH_BYTES,
	TRANSCRIPT_MAX_PRODUCER_BYTES,
	TRANSCRIPT_MAX_ROOM_ASKERS,
	TRANSCRIPT_MAX_TITLE_BYTES,
} from "../application_data.ts";
import { LineRefSchema } from "./line_ref.ts";
import { isRoomAuthor } from "../room/author.ts";
import { ControlSchema, Count, LinkedSchema, Moment, parseState, text, Word } from "./share.ts";

const ItemSchema = z.strictObject({
	text: text(TRANSCRIPT_MAX_TITLE_BYTES),
	state: z.enum(ITEM_STATES),
});
const AnswerSchema = z.strictObject({
	choice: z.nullable(Moment.check(z.maximum(0xff))),
	text: text(TRANSCRIPT_MAX_ANSWER_BYTES),
});
const RequestSchema = z.strictObject({
	prompt: text(TRANSCRIPT_MAX_BODY_BYTES),
	choices: z.array(text(TRANSCRIPT_MAX_TITLE_BYTES)).check(z.maxLength(TRANSCRIPT_MAX_CHOICES)),
	free_text: z.boolean(),
	answer: z.nullable(AnswerSchema),
	control: z.nullable(ControlSchema),
});

/** An entry's body, one key naming its form. The form says how to draw it
 * whatever the entry's label. */
const BodySchema = z.union([
	z.strictObject({ text: text(TRANSCRIPT_MAX_BODY_BYTES) }),
	z.strictObject({
		diff: z.strictObject({ path: text(TRANSCRIPT_MAX_PATH_BYTES), patch: text(TRANSCRIPT_MAX_BODY_BYTES) }),
	}),
	z.strictObject({ list: z.array(ItemSchema).check(z.maxLength(TRANSCRIPT_MAX_ITEMS)) }),
	z.strictObject({ request: RequestSchema }),
	z.strictObject({ child: LinkedSchema }),
	z.strictObject({ data: text(TRANSCRIPT_MAX_BODY_BYTES) }),
	z.strictObject({
		exchange: z.strictObject({ input: text(TRANSCRIPT_MAX_BODY_BYTES), output: text(TRANSCRIPT_MAX_BODY_BYTES) }),
	}),
]);

/** What a copy holds of an entry's body: the body, or a word for why it holds
 * none. */
const ContentSchema = z.union([
	z.strictObject({ body: BodySchema }),
	z.literal("withheld"),
	z.literal("trimmed"),
]);

const EntrySchema = z.strictObject({
	id: Count,
	label: Word,
	voice: z.enum(ENTRY_VOICES),
	/** The line a person's entry came from, when the session numbered it. */
	said: z.optional(LineRefSchema),
	title: text(TRANSCRIPT_MAX_TITLE_BYTES),
	status: z.enum(ENTRY_STATUSES),
	outlined: z.boolean(),
	began: Moment,
	ended: z.nullable(Moment),
	content: ContentSchema,
});

/** Working or waiting by their words, or closed by the object that carries
 * its ending. */
const ProgressSchema = z.union([
	z.enum(PROGRESS_OPEN_WORDS),
	z.strictObject({ [PROGRESS_CLOSED_WORD]: z.enum(ENDING_WORDS) }),
]);

const HeadSchema = z.strictObject({
	title: text(TRANSCRIPT_MAX_TITLE_BYTES),
	producer: text(TRANSCRIPT_MAX_PRODUCER_BYTES),
	progress: ProgressSchema,
	stop: z.nullable(ControlSchema),
	/** The object the work runs within, which outlives it. */
	within: z.nullable(LinkedSchema),
	room_askers: z.optional(z.array(z.custom<string>(isRoomAuthor)).check(z.maxLength(TRANSCRIPT_MAX_ROOM_ASKERS))),
});

/** A transcript's state. */
export const TranscriptSchema = z.strictObject({
	head: HeadSchema,
	entries: z.array(EntrySchema).check(z.maxLength(TRANSCRIPT_MAX_ENTRIES)),
	/** Entries this state no longer holds. */
	gone: Count,
	/** The lowest identity the next entry may take. */
	next: Count,
});

export type Transcript = z.infer<typeof TranscriptSchema>;
export type TranscriptHead = z.infer<typeof HeadSchema>;
export type TranscriptEntry = z.infer<typeof EntrySchema>;
export type TranscriptContent = z.infer<typeof ContentSchema>;
export type TranscriptBody = z.infer<typeof BodySchema>;
export type TranscriptRequest = z.infer<typeof RequestSchema>;

/** The label of a request the turn's askers answer. */
export const QUESTION = "question";

/** Whether `entry` holds code: a change to a file, a tool use, or exact text. */
export function holdsCode(entry: TranscriptEntry): boolean {
	const { content } = entry;
	if (typeof content !== "object") return false;
	return "diff" in content.body || "exchange" in content.body || "data" in content.body;
}

/** Whether a step's name reads as code where it names the step at work: it
 * holds code, or the copy holds none of its body to tell. A question, and a
 * step that holds words, a list, or a request, is named in words, as its
 * record names it. */
export function namedAsCode(entry: TranscriptEntry): boolean {
	return entry.label !== QUESTION && (typeof entry.content !== "object" || holdsCode(entry));
}

/** The request `entry` holds while it still waits for its answer, or null. */
export function openRequest(entry: TranscriptEntry): TranscriptRequest | null {
	const { content } = entry;
	if (entry.ended != null || typeof content !== "object" || !("request" in content.body)) return null;
	return content.body.request.answer == null ? content.body.request : null;
}

/** Whether `transcript` waits on a request this copy's reader may answer:
 * one still open whose control the reader's share kept. */
export function asksReader(transcript: Transcript): boolean {
	return transcript.entries.some((entry) => openRequest(entry)?.control != null);
}

/** The transcript a followed object's state text holds, or null when the text
 * is not JSON or not a transcript this page reads. */
export function parseTranscript(state: string): Transcript | null {
	return parseState(TranscriptSchema, state);
}
