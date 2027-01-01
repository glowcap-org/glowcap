// How a command stands, in the marks and words every piece of work shares.
import { TERMINAL_EXITED_WORD } from "../../../../lib/generated/application_data.ts";
import { liveExited, liveProgressWords, liveRunning } from "../../../../lib/text/live.ts";
import type { ProgressWord } from "../Marks.tsx";
import type { TerminalStatus } from "./drawing.ts";

/** The mark's word: a running command works, and one that exited with
 * anything but 0 failed. */
export function terminalProgress(status: TerminalStatus): ProgressWord {
	if (status === "running") return "working";
	if (typeof status === "string") return status;
	return status[TERMINAL_EXITED_WORD] === 0 ? "done" : "failed";
}

/** The words a reader sees for `status`. */
export function terminalStatusText(status: TerminalStatus): string {
	if (status === "running") return liveRunning;
	if (typeof status === "string") return liveProgressWords[status];
	const code = status[TERMINAL_EXITED_WORD];
	return code === 0 ? liveProgressWords.done : liveExited(code);
}
