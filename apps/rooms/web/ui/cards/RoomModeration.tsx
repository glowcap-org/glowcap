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
import { useRowActs } from "../row_acts.ts";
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
	const session = useRoomsSession();
	const members = useConversationMembers(conv.key);
	const kicks = useRowActs();
	const [asking, setAsking] = useState<string | null>(null);
	const [confirmUnbridge, setConfirmUnbridge] = useState(false);
	const unbridge = useAsyncAction(
		(_signal, { connectionId, leaseId }: AdministeredBridge) => session.removeBridgeLease(connectionId, leaseId),
		useLateRefusal((why) => unbridgeRefused(conv.id, why)),
	);
	// Opening a question, or keeping what it asks about, puts away the refusal
	// the last answer met.
	const ask = (name: string | null) => {
		kicks.clear();
		setAsking(name);
	};
	const askUnbridge = (asked: boolean) => {
		unbridge.clear();
		setConfirmUnbridge(asked);
	};
	const canRemoveMembers = available && conv.grants.has("steward");
	if (!canRemoveMembers && administeredBridge === null) return null;
	const bridgeBadge = conv.bridge?.badge ?? roomBridgeDefault;
	const targets = membersToModerate(members, you);
	const confirming = asking !== null && targets.includes(asking) ? asking : null;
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
									{targets.map((name) => (
										<li className="entry" key={name}>
											<div className="entry-head">
												<span className="entry-name">{name}</span>
												<div className="actions">
													<Button
														variant="quiet"
														disabled={confirming === name || kicks.busy.size > 0}
														onClick={() => ask(name)}
													>
														{moderationKickAsk}
													</Button>
												</div>
											</div>
											{confirming === name && (
												<Confirm
													label={moderationKickLabel(name)}
													say={moderationKickSay(name)}
													keep={roomKeepHere}
													commit={kicks.busy.has(name) ? moderationKicking : moderationKick}
													commitId="convcardKickConfirm"
													busy={kicks.busy.has(name)}
													onKeep={() => ask(null)}
													onCommit={() =>
														kicks.run(
															name,
															() => session.askRoomMemberOut(conv.key, name),
															(why) => kickRefused(name, conv.id, why),
															() => setAsking((open) => open === name ? null : open),
														)}
												/>
											)}
											{kicks.why(name) !== "" && <Said kind="failure">{kicks.why(name)}</Said>}
										</li>
									))}
								</ul>
							)}
					</div>
				</>
			)}
			{administeredBridge !== null && (
				<>
					<h3 className="well-title overline" id="convcardBridgeModerationTitle">
						{moderationBridgeTitle(bridgeBadge)}
					</h3>
					<div className="group well" role="group" aria-labelledby="convcardBridgeModerationTitle">
						<dl className="dirfacts">
							<dt>{moderationBridgeLink}</dt>
							<dd>{administeredBridge.connectionId}/{administeredBridge.leaseId}</dd>
							<dt>{moderationBridgeAuthority}</dt>
							<dd>{moderationBridgeAuthorityHeld(bridgeBadge)}</dd>
						</dl>
						<p className="hint" id="convcardUnbridgeHint">{moderationUnbridgeHint(bridgeBadge)}</p>
						{confirmUnbridge
							? (
								<Confirm
									label={moderationUnbridgeLabel(bridgeBadge)}
									say={roomUnbridgeSay}
									keep={roomKeepBridge}
									commit={unbridge.busy ? moderationUnbridging : moderationUnbridge}
									commitId="convcardUnbridgeConfirm"
									busy={unbridge.busy}
									onKeep={() => askUnbridge(false)}
									onCommit={() => void unbridge.run(administeredBridge)}
								/>
							)
							: (
								<div className="actions">
									<Button
										id="convcardUnbridgeAsk"
										variant="quiet"
										onClick={() => askUnbridge(true)}
									>
										{moderationUnbridgeFrom(bridgeBadge)}
									</Button>
								</div>
							)}
						{unbridge.why !== "" && <Said id="convcardUnbridgeWhy" kind="failure">{unbridge.why}</Said>}
					</div>
				</>
			)}
		</div>
	);
}
