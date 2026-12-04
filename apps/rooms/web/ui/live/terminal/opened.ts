// The terminal's row in the table of kinds the opened view draws.
import { liveTerminalOutput } from "../../../../lib/text/live_opened.ts";
import { defineKind } from "../kind.ts";
import { terminalLine } from "./kind.ts";
import { TerminalBody, TerminalCommand, TerminalStatus } from "./TerminalOpened.tsx";

export const terminalOpened = defineKind(terminalLine, {
	label: liveTerminalOutput,
	Status: TerminalStatus,
	Detail: TerminalCommand,
	Body: TerminalBody,
});
