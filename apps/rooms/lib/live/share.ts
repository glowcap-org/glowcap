// The shapes every kind's state shares: bounded text, counts, words, and the
// controls a share shows.
import * as z from "zod/mini";
import { MAX_WORD_BYTES } from "../generated/application_data.ts";

/** Text a kind bounds at `max` bytes. Text within that bound has no more
 * code units than bytes, so this refuses nothing the kind allows and counts
 * without encoding. */
export function text(max: number) {
	return z.string().check(z.maxLength(max));
}

/** A moment in a producer's or a speaker's milliseconds. */
export const Moment = z.int().check(z.nonnegative());

/** What `state` holds as `schema` reads it, or null when the text is not JSON
 * or not a state this page reads. */
export function parseState<S extends z.ZodMiniType>(schema: S, state: string): z.output<S> | null {
	try {
		return schema.parse(JSON.parse(state));
	} catch {
		// tolerant: text that is not JSON, or not a state, is none, which null says.
		return null;
	}
}

export const Count = Moment.check(z.maximum(0xffff_ffff));
/** A word: the short name a producer or a share chooses. */
export const Word = text(MAX_WORD_BYTES);

/** A reference the state holds beside it, with the word a share must include
 * to show it. */
export const ControlSchema = z.strictObject({ word: Word, reference: Count });
/** Another live object a state links, with the word for its kind. */
export const LinkedSchema = z.strictObject({ kind: Word, reference: Count });
/** A link to an object opened under another, by its kind and number. */
export type Linked = z.infer<typeof LinkedSchema>;
