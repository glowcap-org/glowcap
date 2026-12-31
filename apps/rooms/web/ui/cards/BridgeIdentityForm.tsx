// One Rooms member's own identity on a bridged service, drawn from the
// bridge's declared form.
//
// The bridge says what it needs and Rooms decides what that looks like, so
// nothing here knows any service's fields or states. The form is asked for
// when the surface opens and again when the seat moves, because a form is
// declared for the state its bridge is in now. BridgeFormView owns the
// drawing, the secret custody, and the declared second steps. This owns only
// fetching the declaration and routing a submission to the session.

import { LoadingSurface } from "../controls/Loading.tsx";
import { roomBridgeAway, roomBridgeName, roomBridgeNoForm } from "../../../lib/text/room_authority.ts";
import { useCallback } from "react";
import { useAnswer } from "../behavior/answer.ts";
import { useRoomsSession } from "../controller/session.ts";
import { BridgeFormView } from "./BridgeFormView.tsx";
import { type RoomConv, roomSeat } from "../rooms/conversation.ts";
import type { MemberIdentity } from "../rooms/member_identity.ts";
import { ReadRefused } from "../controls/ReadRefused.tsx";

export function BridgeIdentityForm(
	{ conv, identity, connected, stateKey }: {
		conv: RoomConv;
		/** The member's own link as the roster shows it. */
		identity: Pick<MemberIdentity, "mark" | "network">;
		connected: boolean;
		stateKey: string;
	},
) {
	const session = useRoomsSession();
	// A seat that moves asks again and keeps the form on screen until the
	// answer, so what is half-typed in it stays.
	const ask = useCallback(async () => await session.bridgeForm(conv.key), [session, conv.key]);
	const { value: form, refused, reading, again } = useAnswer(ask, stateKey);

	// Under a form already read, what it says may have changed since.
	const unread = refused != null &&
		<ReadRefused id="convcardBridgeUnread" why={refused} reading={reading} again={again} />;
	if (form == null) {
		// A member not seated now is asked for a form once they are again.
		const none = form === null && <p className="empty">{connected ? roomBridgeNoForm : roomBridgeAway}</p>;
		return unread || none
			? <div className="group well">{unread || none}</div>
			: <LoadingSurface what={roomBridgeName(conv.bridge)} layout="pane" />;
	}
	return (
		<div className="group well" role="group" aria-label={form.title}>
			<div className="launch-copy">
				<p className="launch-title">
					{form.title}
					{identity.mark != null && (
						<span className="chip bridge-chip" id="convcardBridgeMark" data-network={identity.network}>
							{identity.mark}
						</span>
					)}
				</p>
				<p className="hint" id="convcardBridgeState" role="status">{form.said}</p>
			</div>
			<BridgeFormView
				form={form}
				seat={roomSeat(conv)?.key}
				idPrefix="convcardBridge"
				group="bridge-identity"
				connected={connected}
				onAct={(action, answers, secrets) =>
					session.submitBridgeForm(conv.key, form.scope, action, answers, secrets)}
			/>
			{unread}
		</div>
	);
}
