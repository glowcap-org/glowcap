// A direct line's reconnect as its two places draw it, in a chunk of its own.
// The attempt and the press come from `DirectReconnectPlaces.tsx`, which says
// why there are two places and how they share one attempt.
import type { ReactNode } from "react";
import { directNeedsReconnect, type DmConv } from "../conversation.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { TextLine } from "../TextLine.tsx";
import {
	directDirectoryAway,
	directPeerUnavailable,
	directReconnect,
	directReconnecting,
} from "../../../lib/text/direct_reconnect.ts";
import type { DirectAttempt } from "./DirectReconnectPlaces.tsx";
import { DIRECT_UNCERTAIN } from "../../../lib/failure_data.ts";
import { failureSaid, failureSummary } from "../../../lib/text/failure.ts";

/** The press itself, drawn the same in both places. */
function Press({ id, attempt }: { id: string; attempt: DirectAttempt }) {
	return (
		<Button
			id={id}
			data-arrival="rise"
			type="button"
			busy={attempt.busy}
			busyLabel={directReconnecting}
			onClick={attempt.reconnect}
		>
			{directReconnect}
		</Button>
	);
}

/** In the composer's send slot (with `send`): the press while it is offered,
 * `send` otherwise, and the composer's status line says why a press was
 * refused. At the top of a closed direct conversation (without it): the press,
 * or why there is none, and why the last press was refused. */
export function DirectReconnectView(
	{ conv, attempt, send }: { conv: DmConv; attempt: DirectAttempt; send?: ReactNode },
) {
	if (send !== undefined) return attempt.offered ? <Press id="dmReconnectSend" attempt={attempt} /> : send;
	if (!directNeedsReconnect(conv)) return null;
	return (
		<div className="actions">
			{conv.openingUncertain === true && (
				// A viewer who may not reconnect is told what happened, not to press.
				<TextLine reveal>
					{attempt.bar !== "permission" ? failureSaid(DIRECT_UNCERTAIN) : failureSummary(DIRECT_UNCERTAIN)}
				</TextLine>
			)}
			{attempt.offered
				? <Press id="dmReconnect" attempt={attempt} />
				: (attempt.bar === "away" || attempt.bar === "gone") && (
					<TextLine reveal>{attempt.bar === "away" ? directDirectoryAway : directPeerUnavailable}</TextLine>
				)}
			{attempt.why !== "" && <Said kind="failure">{attempt.why}</Said>}
		</div>
	);
}
