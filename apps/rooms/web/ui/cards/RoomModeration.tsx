// Live moderation operations for one room membership and its IRC bridge.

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
	roomBridgeName,
	roomKeepBridge,
	roomKeepHere,
	roomModerationTitle,
	roomUnbridgeSay,
} from "../../../lib/text/room_authority.ts";
import { factPending, kickRefused, unbridgeRefused } from "../../../lib/text/controls.ts";
import { useState } from "react";
import { useAskedAction } from "../behavior/late_refusal.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { useSessionActs } from "../session/acts.ts";
import { useConversationMembers } from "../state/use_state.ts";
import { Said } from "../controls/Said.tsx";
import type { AdministeredBridge } from "../state/operations/capabilities.ts";
import type { RoomConv } from "../state/chat/conversation.ts";
import type { RoomMemberState } from "../../../lib/room/presence.ts";

function membersToModerate(members: ReadonlyMap<string, RoomMemberState>, you: string): string[] {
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
	// The session takes one such change to a room at a time.
	const [kicking, setKicking] = useState(false);
	const canRemoveMembers = available && conv.grants.has("steward");
	const targets = membersToModerate(members, you);
	return (
		<div className="group" role="group" aria-label={roomModerationTitle}>
			{canRemoveMembers && (
				<>
					<h3 className="well-title overline" id="convcardMemberModerationTitle">{moderationMembers}</h3>
					<div className="group well" role="group" aria-labelledby="convcardMemberModerationTitle">
						<p className="hint guidance">{moderationKickHint}</p>
						{members.size === 0
							? <p className="empty">{factPending}</p>
							: targets.length === 0
							? <p className="empty">{moderationNobodyElse}</p>
							: (
								<ul className="entries">
									{targets.map((name) => (
										<Member
											key={name}
											conv={conv}
											name={name}
											kicking={kicking}
											onKicking={setKicking}
										/>
									))}
								</ul>
							)}
					</div>
				</>
			)}
			{administeredBridge !== null && <Bridge conv={conv} bridge={administeredBridge} />}
		</div>
	);
}

/** One member online here, with the act that asks them to leave. While one
 * member is asked, `kicking`, no other can be. */
function Member({ conv, name, kicking, onKicking }: {
	conv: RoomConv;
	name: string;
	kicking: boolean;
	onKicking: (kicking: boolean) => void;
}) {
	const acts = useSessionActs();
	const { asking, ask, act: kick, question } = useAskedAction(
		() => {
			onKicking(true);
			return acts.askRoomMemberOut(conv.key, name).finally(() => onKicking(false));
		},
		(why) => kickRefused(name, conv.id, why),
	);
	return (
		<li className="entry">
			<div className="entry-head">
				<span className="entry-name">{name}</span>
				<div className="actions">
					{!asking && (
						<Button id={`convcardKickAsk-${name}`} variant="quiet" onClick={() => ask(true)}>
							{moderationKickAsk}
						</Button>
					)}
				</div>
			</div>
			{asking && (
				<Confirm
					label={moderationKickLabel(name)}
					say={moderationKickSay(name)}
					keep={roomKeepHere}
					commit={kick.busy ? moderationKicking : moderationKick}
					commitId={`convcardKickConfirm-${name}`}
					commitDisabled={kicking && !kick.busy}
					{...question}
				/>
			)}
			{kick.why !== "" && <Said kind="failure">{kick.why}</Said>}
		</li>
	);
}

/** The room's bridge, with the act that takes it down. */
function Bridge({ conv, bridge }: { conv: RoomConv; bridge: AdministeredBridge }) {
	const acts = useSessionActs();
	const { asking, ask, act: unbridge, question } = useAskedAction(
		() => acts.removeBridgeLease(bridge.connectionId, bridge.leaseId),
		(why) => unbridgeRefused(conv.id, why),
	);
	const badge = roomBridgeName(conv.bridge);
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
				<p className="hint guidance" id="convcardUnbridgeHint">{moderationUnbridgeHint(badge)}</p>
				{asking
					? (
						<Confirm
							label={moderationUnbridgeLabel(badge)}
							say={roomUnbridgeSay}
							keep={roomKeepBridge}
							commit={unbridge.busy ? moderationUnbridging : moderationUnbridge}
							commitId="convcardUnbridgeConfirm"
							{...question}
						/>
					)
					: (
						<div className="actions">
							<Button
								id="convcardUnbridgeAsk"
								variant="quiet"
								onClick={() => ask(true)}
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
