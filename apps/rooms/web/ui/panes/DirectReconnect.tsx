// A direct line's reconnect as its two places draw it, in a chunk of its own.
// The attempt and the press come from `DirectReconnectPlaces.tsx`, which says
// why there are two places and how they share one attempt.
import type { ReactNode } from "react";
import type { DmConv } from "../conversation.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { TextLine } from "../TextLine.tsx";
import {
	directPeerUnavailable,
	directReconnect,
	directReconnecting,
	directReconnectNotYours,
} from "../../../lib/text/conversation.ts";
import type { DirectAttempt } from "./DirectReconnectPlaces.tsx";
import { DIRECT_UNCERTAIN } from "../../../lib/failure_data.ts";
import { failureSaid } from "../../../lib/text/failure.ts";

/** Whether `conv`'s line can be reconnected, and whether the reader may
 * press: a closed line whose same registration is reachable, an opening
 * whose outcome is unknown, which the session retries as it stands, or an
 * `attempt` under way, which stays until the session answers it. */
function useOffer(
	conv: DmConv,
	attempt: DirectAttempt,
): { available: boolean; offered: boolean; permitted: boolean } {
	const permitted = useSessionPermission("interactWorkspace");
	const peer = useRoomsState((state) => state.dirs.get(conv.dir)?.dmablePeers.get(conv.id.toLowerCase()));
	// The attempt is busy while the session retries the opening, whichever
	// page asked, so every page shows the press as Reconnecting.
	const pressing = attempt.busy;
	const available = pressing || conv.openingUncertain === true ||
		(conv.peerRegistrationId !== "" && peer?.registrationId === conv.peerRegistrationId);
	const shown = pressing || conv.line === "closed" || conv.openingUncertain === true;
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
	const { available, offered, permitted } = useOffer(conv, attempt);
	if (send !== undefined) return offered ? <Press id="dmReconnectSend" attempt={attempt} /> : send;
	if (conv.line !== "closed" && conv.openingUncertain !== true && !attempt.busy) return null;
	return (
		<div className="actions">
			{conv.openingUncertain === true && (
				<TextLine reveal>
					{permitted ? failureSaid(DIRECT_UNCERTAIN) : failureSaid(DIRECT_UNCERTAIN, directReconnectNotYours)}
				</TextLine>
			)}
			{offered
				? <Press id="dmReconnect" attempt={attempt} />
				: !available
				? <TextLine reveal>{directPeerUnavailable}</TextLine>
				: !permitted && conv.openingUncertain !== true && (
					// A reader who may not press is told who can, as the other
					// surfaces tell them.
					<TextLine reveal>{directReconnectNotYours}</TextLine>
				)}
			{attempt.why !== "" && <Said kind="failure">{attempt.why}</Said>}
		</div>
	);
}
