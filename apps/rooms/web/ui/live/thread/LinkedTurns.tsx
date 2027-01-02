// Turn records available through the object being viewed, even without its chat.
import { useId } from "react";
import { liveTurnLabel } from "../../../../lib/text/live_opened.ts";
import { liveLoading } from "../../../../lib/text/live_parts.ts";
import type { TurnPlace } from "../../../../lib/live/thread.ts";
import { LoadingLine } from "../../controls/Loading.tsx";
import type { Opened } from "../../session/following.ts";
import type { LiveUnder } from "../kind.ts";
import { OpenedMark, StatusMark } from "../Marks.tsx";
import { OpensHead } from "../transcript/Beneath.tsx";

interface LinkedTurn {
	kind: string;
	reference: number;
	place?: TurnPlace;
}

export function LinkedTurns(
	{ heading, turns, under, publicWatch }: {
		heading: string;
		turns: readonly LinkedTurn[];
		under: LiveUnder;
		publicWatch?: boolean;
	},
) {
	const id = useId();
	return (
		<section className="live-thread-turns" aria-labelledby={id}>
			<h3 className="live-under-head" id={id}>{heading}</h3>
			<ol className="live-entries">
				{turns.map((turn) => <Turn key={turn.reference} turn={turn} under={under} publicWatch={publicWatch} />)}
			</ol>
		</section>
	);
}

function Turn({ turn, under, publicWatch }: { turn: LinkedTurn; under: LiveUnder; publicWatch?: boolean }) {
	const opened: Opened = { number: turn.reference, kind: turn.kind };
	return under.drawStanding(opened, (standing) => {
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
					title={reading?.title ?? note ?? <LoadingLine said={liveLoading} />}
					opens={(opener) => under.open(opened, opener, turn.place ?? null, publicWatch)}
				/>
			</li>
		);
	});
}
