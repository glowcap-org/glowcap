// The kinds of live object a line can point at, as a line draws them. The page
// knows no kind beyond this table and `opened_kinds.ts`. A link whose kind has
// no row here draws nothing and is never followed. A new kind is its word in
// `drawn.ts`, a row in each table, and its components.
import { TERMINAL_KIND, TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import { type DrawnWord, drawsCard } from "./drawn.ts";
import type { LiveLineKind } from "./kind.ts";
import { terminalKind } from "./terminal/kind.ts";
import { transcriptKind } from "./transcript/kind.ts";

const KINDS: Readonly<Record<DrawnWord, LiveLineKind>> = {
	[TRANSCRIPT_KIND]: transcriptKind,
	[TERMINAL_KIND]: terminalKind,
};

/** The kind a word names, or null when a line draws no such kind. */
export function liveKind(word: string): LiveLineKind | null {
	return drawsCard(word) ? KINDS[word] : null;
}
