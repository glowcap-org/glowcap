// One Rooms member's own identity on a bridged service, drawn from the
// bridge's declared form.
//
// The bridge says what it needs and Rooms decides what that looks like, so
// nothing here knows any service's fields or states. The form is asked for
// when the surface opens and again when the seat moves, because a form is
// declared for the state its bridge is in now. BridgeFormView owns the
// drawing, the secret custody, and the declared second steps. This owns only
// fetching the declaration and routing a submission to the session.

import { LoadingSurface } from "../Loading.tsx";
import { roomBridgeAway, roomBridgeDefault, roomBridgeNoForm } from "../../../lib/text/room_authority.ts";
import { useCallback } from "react";
import { useAnswer } from "../answer.ts";
import { useRoomsSession } from "../controller/session.ts";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { BridgeFormView } from "./BridgeFormView.tsx";
import type { RoomConv } from "../conversation.ts";
import { partTryAgain } from "../../../lib/text/page.ts";

export function BridgeIdentityForm(
	{ conv, connected, stateKey }: { conv: RoomConv; connected: boolean; stateKey: string },
) {
	const session = useRoomsSession();
	// A seat that moves asks again and keeps the form on screen until the
	// answer, so what is half-typed in it stays.
	const ask = useCallback(async () => await session.bridgeForm(conv.key), [session, conv.key]);
	const { value: form, refused, reading, again } = useAnswer(ask, stateKey);

	// Under a form already read, what it says may have changed since.
	const unread = refused != null && (
		<>
			<Said id="convcardBridgeUnread" kind="failure">{refused}</Said>
			<div className="actions">
				<Button variant="quiet" busy={reading} onClick={again}>
					{partTryAgain}
				</Button>
			</div>
		</>
	);
	if (form == null) {
		// A member not seated now is asked for a form once they are again.
		const none = form === null && <p className="empty">{connected ? roomBridgeNoForm : roomBridgeAway}</p>;
		return unread || none
			? <div className="group well">{unread || none}</div>
			: <LoadingSurface what={conv.bridge?.badge ?? roomBridgeDefault} layout="pane" />;
	}
	return (
		<div className="group well" role="group" aria-label={form.title}>
			<p className="group-label">{form.title}</p>
			<p className="hint" id="convcardBridgeState">{form.said}</p>
			<BridgeFormView
				form={form}
				seat={conv.seat?.key}
				idPrefix="convcardBridge"
				group="bridge-identity"
				connected={connected}
				standingIssue={conv.bridgeIssue}
				onAct={(action, answers, secrets) =>
					session.submitBridgeForm(conv.key, form.scope, action, answers, secrets)}
			/>
			{unread}
		</div>
	);
}
