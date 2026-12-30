// A direct line's reconnect as its two places draw it, in a chunk of its own.
// The attempt and the press come from `DirectReconnectPlaces.tsx`, which says
// why there are two places and how they share one attempt.
import type { ReactNode } from "react";
import type { DmConv } from "../conversation.ts";
import { directPeer } from "../directory.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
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

/** Whether the press is offered, whether the reader may press at all, and why
 * `conv`'s line cannot be reconnected now. It can when it is closed and its
 * directory is connected and lists the same registration, or when its opening
 * has an unknown outcome, which the session retries as it stands. A press under
 * way stays, since it waits for the directory. */
function useOffer(conv: DmConv, busy: boolean): { offered: boolean; permitted: boolean; unavailable: string } {
	const permitted = useSessionPermission("interactWorkspace");
	const here = useRoomsState((state) =>
		directPeer(state.dirs.get(conv.dir), conv.id, conv.peerRegistrationId) === "here"
	);
	const away = useRoomsState((state) => state.dirs.get(conv.dir)?.session !== "connected");
	const uncertain = conv.openingUncertain === true;
	const unavailable = uncertain || busy ? "" : away ? directDirectoryAway : here ? "" : directPeerUnavailable;
	const shown = conv.line === "closed" || uncertain;
	return { offered: shown && unavailable === "" && permitted, permitted, unavailable };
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
	const { offered, permitted, unavailable } = useOffer(conv, attempt.busy);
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
				: unavailable !== "" && <TextLine reveal>{unavailable}</TextLine>}
			{attempt.why !== "" && <Said kind="failure">{attempt.why}</Said>}
		</div>
	);
}
