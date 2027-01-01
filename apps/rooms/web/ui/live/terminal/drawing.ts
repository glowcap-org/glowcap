// A terminal as the page draws it. The terminal kind's own screen reads the
// bytes and answers lines of styled text, so the page never reads an escape
// sequence. Every word here is the kind's, generated from it.
import * as z from "zod/mini";
import {
	TERMINAL_EXITED_WORD,
	TERMINAL_LINES_WORD,
	TERMINAL_MARKS,
	TERMINAL_MAX_COLUMNS,
	TERMINAL_MAX_HISTORY_ROWS,
	TERMINAL_MAX_ROWS,
	TERMINAL_PAINT_WORDS,
	TERMINAL_PALETTE_WORD,
	TERMINAL_RGB_WORD,
	TERMINAL_STATUS_WORDS,
	TERMINAL_WITHHELD_WORD,
} from "../../../../lib/generated/application_data.ts";
import { ControlSchema } from "../../../../lib/live/share.ts";
import { applicationProjection, terminalDrawingOf } from "../../rust/application.ts";

/** The reader's own colors where inverse swaps them, one of the sixteen a
 * theme sets, or a color of the command's own. */
const PaintSchema = z.union([
	z.enum(TERMINAL_PAINT_WORDS),
	z.strictObject({ [TERMINAL_PALETTE_WORD]: z.int().check(z.nonnegative(), z.maximum(15)) }),
	z.strictObject({ [TERMINAL_RGB_WORD]: z.string().check(z.regex(/^#[0-9a-f]{6}$/)) }),
]);

// Each bound below is what the Rust drawing (`live/terminal/drawing.rs`) can
// emit, so a schema never refuses a drawing the kind made.
//
// A run holds the characters of adjacent cells that share a style, one
// character per cell, and a row holds at most `MAX_COLUMNS` cells. A character
// is at most two UTF-16 units, so a run's text is at most twice that. A row has
// at most one run per cell, and a run carries each mark at most once.
const RunSchema = z.strictObject({
	text: z.string().check(z.maxLength(2 * TERMINAL_MAX_COLUMNS)),
	ink: z.nullable(PaintSchema),
	paper: z.nullable(PaintSchema),
	marks: z.array(z.enum(TERMINAL_MARKS)).check(z.maxLength(TERMINAL_MARKS.length)),
});

const LineSchema = z.strictObject({
	runs: z.array(RunSchema).check(z.maxLength(TERMINAL_MAX_COLUMNS)),
	rest: z.nullable(PaintSchema),
});

/** Running, stopped, or lost by their words, or exited by the object that
 * carries its status. */
const StatusSchema = z.union([
	z.enum(TERMINAL_STATUS_WORDS),
	z.strictObject({ [TERMINAL_EXITED_WORD]: z.int() }),
]);

/** The rows to draw, or the word for a copy that holds none of them.
 * `printed` tells a cleared screen from a command that never wrote. */
const OutputSchema = z.union([
	z.strictObject({
		[TERMINAL_LINES_WORD]: z.strictObject({
			gone: z.int().check(z.nonnegative()),
			printed: z.boolean(),
			// The scrollback the screen keeps, then the rows of the screen itself.
			lines: z.array(LineSchema).check(z.maxLength(TERMINAL_MAX_HISTORY_ROWS + TERMINAL_MAX_ROWS)),
		}),
	}),
	z.literal(TERMINAL_WITHHELD_WORD),
]);

export const DrawingSchema = z.strictObject({
	title: z.string(),
	command: z.string(),
	status: StatusSchema,
	control: z.nullable(ControlSchema),
	output: OutputSchema,
});

export type TerminalDrawing = z.infer<typeof DrawingSchema>;
export type TerminalStatus = z.infer<typeof StatusSchema>;
export type TerminalLine = z.infer<typeof LineSchema>;
export type TerminalPaint = z.infer<typeof PaintSchema>;

/** The drawing of a followed terminal's state text, or null when the text is
 * not a terminal the kind holds. */
export function readTerminal(state: string): TerminalDrawing | null {
	const drawn = terminalDrawingOf(state);
	return drawn == null ? null : applicationProjection(drawn, DrawingSchema, "terminal drawing");
}
