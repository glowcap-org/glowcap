// The terminal's row in the table of kinds, as a line draws it.
import { defineLineKind, type LineParts } from "../kind.ts";
import { readTerminal, type TerminalDrawing } from "./drawing.ts";
import { TerminalLine } from "./TerminalLine.tsx";
import { terminalProgress, terminalStatusText } from "./status.ts";

export const terminalLine: LineParts<TerminalDrawing> = {
	parse: readTerminal,
	title: (drawing) => drawing.title,
	icon: "prompt",
	shape: "columns",
	stands: (drawing) => terminalStatusText(drawing.status),
	progress: (drawing) => terminalProgress(drawing.status),
	Line: TerminalLine,
	// A command's line has no words of its own to give.
	words: () => null,
};

export const terminalKind = defineLineKind(terminalLine);
