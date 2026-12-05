// Turn records available through the object being viewed, even without its chat.
import { useId } from "react";
import { liveTurnLabel } from "../../../../lib/text/live_opened.ts";
import { liveLoading } from "../../../../lib/text/live_parts.ts";
import type { Opened } from "../../session/managed/following.ts";
import type { LiveUnder } from "../kind.ts";
import { OpenedMark, StatusMark } from "../Marks.tsx";
import { OpensHead } from "../transcript/Beneath.tsx";

export function LinkedTurns(
	{ heading, turns, under }: {
		heading: string;
		turns: readonly { kind: string; reference: number }[];
		under: LiveUnder;
	},
) {
	const id = useId();
	return (
		<section className="live-thread-turns" aria-labelledby={id}>
			<h3 className="live-under-head" id={id}>{heading}</h3>
			<ol className="live-entries">
				{turns.map(({ kind, reference }) => (
					<Turn key={reference} opened={{ number: reference, kind }} under={under} />
				))}
			</ol>
		</section>
	);
}

function Turn({ opened, under }: { opened: Opened; under: LiveUnder }) {
	const standing = under.useStanding(opened);
	if (standing == null || standing.form === "gone") return null;
	const reading = standing.form === "reading" ? standing.reading : null;
	const note = standing.form === "note" ? standing.note : null;
	return (
		<li className="live-entry" data-form="opens">
			<OpensHead
				mark={reading == null
					? <StatusMark status={note == null ? "pending" : "failed"} />
					: <OpenedMark word={reading.progress} stands={reading.stands} />}
				label={liveTurnLabel}
				title={reading?.title ?? note ?? liveLoading}
				opens={(opener) => under.open(opened, opener, null)}
			/>
		</li>
	);
}
