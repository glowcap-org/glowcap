// A direct line's reconnect as its two places draw it, in a chunk of its own.
// The attempt and the press come from `DirectReconnectPlaces.tsx`, which says
// why there are two places and how they share one attempt.
import type { ReactNode } from "react";
import type { DmConv } from "../conversation.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { TextLine } from "../TextLine.tsx";
import { directPeerUnavailable, directReconnect, directReconnecting } from "../../../lib/text/conversation.ts";
import type { DirectAttempt } from "./DirectReconnectPlaces.tsx";
import { DIRECT_UNCERTAIN } from "../../../lib/failure_data.ts";
import { failureSaid, failureSummary } from "../../../lib/text/failure.ts";

/** Whether `conv`'s line can be reconnected, and whether the reader may
 * press: a closed line whose same registration is reachable, or an opening
 * whose outcome is unknown, which the session retries as it stands. */
function useOffer(conv: DmConv): { available: boolean; offered: boolean; permitted: boolean } {
	const permitted = useSessionPermission("interactWorkspace");
	const peer = useRoomsState((state) => state.dirs.get(conv.dir)?.dmablePeers.get(conv.id.toLowerCase()));
	const available = conv.openingUncertain === true ||
		(conv.peerRegistrationId !== "" && peer?.registrationId === conv.peerRegistrationId);
	const shown = conv.line === "closed" || conv.openingUncertain === true;
	return { available, offered: shown && available && permitted, permitted };
}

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
	const { available, offered, permitted } = useOffer(conv);
	if (send !== undefined) return offered ? <Press id="dmReconnectSend" attempt={attempt} /> : send;
	if (conv.line !== "closed" && conv.openingUncertain !== true) return null;
	return (
		<div className="actions">
			{conv.openingUncertain === true && (
				// A viewer who may not reconnect is told what happened, not to press.
				<TextLine reveal>
					{permitted ? failureSaid(DIRECT_UNCERTAIN) : failureSummary(DIRECT_UNCERTAIN)}
				</TextLine>
			)}
			{offered
				? <Press id="dmReconnect" attempt={attempt} />
				: !available && <TextLine reveal>{directPeerUnavailable}</TextLine>}
			{attempt.why !== "" && <Said kind="failure">{attempt.why}</Said>}
		</div>
	);
}
