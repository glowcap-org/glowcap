// Where a record's work is done. For a turn that runs within an agent's
// session, that is the session's chip, drawn by the thread's kind and named
// by the words it shows, which opens the session over the record. It stands
// at the right end of the status line, opposite the ring and its words, as
// the conversation's chips stand by its send: what opens another live object
// sits at the bottom right. The chip holds its place while the session's copy
// is on its way, so nothing on the line moves when it arrives. A session that
// ended, or that the view cannot reach now, dims its chip, since what it last
// said may no longer hold. A record that runs within nothing the view reaches
// names its producer on the top line beside the dismiss instead.
import { PROGRESS_OPEN_WORDS } from "../../../../lib/application_data.ts";
import type { Transcript } from "../../../../lib/live/transcript.ts";
import type { Opened } from "../../session/managed/following.ts";
import type { LiveDrawn, LiveUnder } from "../kind.ts";
import { ClampLabel } from "../../Clamp.tsx";
import { LiveChip } from "../LiveChip.tsx";

/** The object `value` links to when the view can draw its kind. */
export function withinOf(value: Transcript, under: LiveUnder | null): Opened | null {
	const { within } = value.head;
	return within != null && under?.draws(within.kind) ? { number: within.reference, kind: within.kind } : null;
}

const OPEN_WORDS: ReadonlySet<string> = new Set(PROGRESS_OPEN_WORDS);

/** The chip of the object a record runs within, opening it over the record. */
export function WithinChip({ opened, under }: { opened: Opened; under: LiveUnder }) {
	const standing = under.useStanding(opened);
	// An object the view will not read, gone or out of reach with no copy,
	// gives up its place rather than holding an empty one on the status line.
	if (standing?.form === "gone" || standing?.form === "note") return null;
	const reading = standing?.form === "reading" ? standing.reading : null;
	const holds = standing?.form === "reading" && !standing.dim && OPEN_WORDS.has(standing.reading.progress);
	const onOpen = (opener: HTMLElement) => under.open(opened, opener);
	return (
		<div className="live-within" data-dim={reading == null || holds ? undefined : ""}>
			{reading != null && <LiveChip onOpen={onOpen}>{reading.line.card}</LiveChip>}
		</div>
	);
}

/** The top line's identity for a record that runs within nothing the view
 * reaches: its producer's name. */
export function TranscriptWhere({ value, under }: LiveDrawn<Transcript>) {
	if (withinOf(value, under) != null) return null;
	return (
		<span className="live-meta live-where">
			<ClampLabel className="live-producer">{value.head.producer}</ClampLabel>
		</span>
	);
}
