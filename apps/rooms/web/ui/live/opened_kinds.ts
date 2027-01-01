// The kinds of live object the opened view draws, and what each draws there.
// This table loads with the opened view, so the page carries none of it until
// a reader opens a line. A kind here that `kinds.ts` also names reads the same
// line, and a kind only an opened view reaches, such as the thread a turn runs
// within or a bot behind its operator link, has a row here alone.
import { BOT_KIND, TERMINAL_KIND, THREAD_KIND, TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import { botOpened } from "./bot/opened.ts";
import type { LiveKind } from "./kind.ts";
import { terminalOpened } from "./terminal/opened.ts";
import { threadKind } from "./thread/kind.ts";
import { transcriptOpened } from "./transcript/opened.ts";

const KINDS: ReadonlyMap<string, LiveKind> = new Map([
	[TRANSCRIPT_KIND, transcriptOpened],
	[TERMINAL_KIND, terminalOpened],
	[THREAD_KIND, threadKind],
	[BOT_KIND, botOpened],
]);

/** The whole kind a word names, or null when the opened view draws no such kind. */
export function openedKind(word: string): LiveKind | null {
	return KINDS.get(word) ?? null;
}
