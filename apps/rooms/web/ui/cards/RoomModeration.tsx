// Live moderation operations for one room membership and its IRC bridge.

import { useState } from "react";
import {
	moderationBridgeAuthority,
	moderationBridgeAuthorityHeld,
	moderationBridgeLink,
	moderationBridgeTitle,
	moderationKick,
	moderationKickAsk,
	moderationKickHint,
	moderationKicking,
	moderationKickLabel,
	moderationKickSay,
	moderationMembers,
	moderationNobodyElse,
	moderationUnbridge,
	moderationUnbridgeFrom,
	moderationUnbridgeHint,
	moderationUnbridgeLabel,
	moderationUnbridging,
	roomBridgeDefault,
	roomKeepBridge,
	roomKeepHere,
	roomModerationTitle,
	roomUnbridgeSay,
} from "../../../lib/text/room_authority.ts";
import { kickRefused, unbridgeRefused } from "../../../lib/text/controls.ts";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useConversationMembers } from "../hooks.ts";
import { Said } from "../Said.tsx";
import type { AdministeredBridge } from "../ops/capabilities.ts";
import type { RoomConv, Standing } from "../conversation.ts";

function membersToModerate(members: ReadonlyMap<string, Standing>, you: string): string[] {
	return [...members]
		.filter(([name, standing]) => standing.online && name !== you)
		.map(([name]) => name)
		.sort((a, b) => a.localeCompare(b));
}

/** Operations exposed by the live capabilities this session holds.
 * Member removal answers to a room moderator. Unbridging answers to the IRC
 * gateway for this directory. Neither authority stands in for the other. */
export function RoomModeration(
	{ conv, you, available, administeredBridge }: {
		conv: RoomConv;
		you: string;
		available: boolean;
		administeredBridge: AdministeredBridge | null;
	},
) {
	const members = useConversationMembers(conv.key);
	const canRemoveMembers = available && conv.grants.has("steward");
	if (!canRemoveMembers && administeredBridge === null) return null;
	const targets = membersToModerate(members, you);
	return (
		<div className="group" role="group" aria-label={roomModerationTitle}>
			{canRemoveMembers && (
				<>
					<h3 className="well-title overline" id="convcardMemberModerationTitle">{moderationMembers}</h3>
					<div className="group well" role="group" aria-labelledby="convcardMemberModerationTitle">
						<p className="hint guidance">{moderationKickHint}</p>
						{targets.length === 0
							? <p className="empty">{moderationNobodyElse}</p>
							: (
								<ul className="entries">
									{targets.map((name) => <Member key={name} conv={conv} name={name} />)}
								</ul>
							)}
					</div>
				</>
			)}
			{administeredBridge !== null && <Bridge conv={conv} bridge={administeredBridge} />}
		</div>
	);
}

/** One member online here, with the act that asks them to leave. */
function Member({ conv, name }: { conv: RoomConv; name: string }) {
	const session = useRoomsSession();
	const [asking, setAsking] = useState(false);
	const kick = useAsyncAction(async () => {
		const why = await session.askRoomMemberOut(conv.key, name);
		if (why === "") setAsking(false);
		return why;
	}, useLateRefusal((why) => kickRefused(name, conv.id, why)));
	// Opening the question, or keeping the member, puts away the last refusal.
	const ask = (asked: boolean) => {
		kick.clear();
		setAsking(asked);
	};
	return (
		<li className="entry">
			<div className="entry-head">
				<span className="entry-name">{name}</span>
				<div className="actions">
					<Button variant="quiet" disabled={asking} onClick={() => ask(true)}>{moderationKickAsk}</Button>
				</div>
			</div>
			{asking && (
				<Confirm
					label={moderationKickLabel(name)}
					say={moderationKickSay(name)}
					keep={roomKeepHere}
					commit={kick.busy ? moderationKicking : moderationKick}
					commitId={`convcardKickConfirm-${name}`}
					busy={kick.busy}
					onKeep={() => ask(false)}
					onCommit={() => void kick.run()}
				/>
			)}
			{kick.why !== "" && <Said kind="failure">{kick.why}</Said>}
		</li>
	);
}

/** The room's bridge, with the act that takes it down. */
function Bridge({ conv, bridge }: { conv: RoomConv; bridge: AdministeredBridge }) {
	const session = useRoomsSession();
	const [confirmUnbridge, setConfirmUnbridge] = useState(false);
	const unbridge = useAsyncAction(
		() => session.removeBridgeLease(bridge.connectionId, bridge.leaseId),
		useLateRefusal((why) => unbridgeRefused(conv.id, why)),
	);
	const askUnbridge = (asked: boolean) => {
		unbridge.clear();
		setConfirmUnbridge(asked);
	};
	const badge = conv.bridge?.badge ?? roomBridgeDefault;
	return (
		<>
			<h3 className="well-title overline" id="convcardBridgeModerationTitle">
				{moderationBridgeTitle(badge)}
			</h3>
			<div className="group well" role="group" aria-labelledby="convcardBridgeModerationTitle">
				<dl className="dirfacts">
					<dt>{moderationBridgeLink}</dt>
					<dd>{bridge.connectionId}/{bridge.leaseId}</dd>
					<dt>{moderationBridgeAuthority}</dt>
					<dd>{moderationBridgeAuthorityHeld(badge)}</dd>
				</dl>
				<p className="hint" id="convcardUnbridgeHint">{moderationUnbridgeHint(badge)}</p>
				{confirmUnbridge
					? (
						<Confirm
							label={moderationUnbridgeLabel(badge)}
							say={roomUnbridgeSay}
							keep={roomKeepBridge}
							commit={unbridge.busy ? moderationUnbridging : moderationUnbridge}
							commitId="convcardUnbridgeConfirm"
							busy={unbridge.busy}
							onKeep={() => askUnbridge(false)}
							onCommit={() => void unbridge.run()}
						/>
					)
					: (
						<div className="actions">
							<Button
								id="convcardUnbridgeAsk"
								variant="quiet"
								onClick={() => askUnbridge(true)}
							>
								{moderationUnbridgeFrom(badge)}
							</Button>
						</div>
					)}
				{unbridge.why !== "" && <Said id="convcardUnbridgeWhy" kind="failure">{unbridge.why}</Said>}
			</div>
		</>
	);
}
