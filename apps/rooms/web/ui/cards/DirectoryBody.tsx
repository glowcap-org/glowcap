// What the directory's card says under its title: its facts, where the reader
// stands on it, and the way to leave.

import { useEffect, useState } from "react";
import { useShallow } from "zustand/react/shallow";
import type { DirView } from "../state/rooms/directory.ts";
import { useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { leavingLosesOn } from "../state/all.ts";
import { useAppActs } from "../state/app_acts.ts";
import { leaveRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useSessionActs } from "../session/acts.ts";
import { Confirm } from "../controls/Confirm.tsx";
import { Button } from "../controls/Button.tsx";
import { WorkingAction } from "../controls/WorkingAction.tsx";
import { StandingMenu } from "../rooms/Standing.tsx";
import { CopyField } from "../controls/Copy.tsx";
import { DirectoryFacts } from "./DirectoryFacts.tsx";
import { Said } from "../controls/Said.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import {
	directoryLeaveKeep,
	directoryLeaveLabel,
	factCopyAddressFor,
	leaveDropsAuthority,
	leaveDropsUnsent,
	memberStanding,
} from "../../../lib/text/conversation.ts";
import { directoryRoomsCount } from "../../../lib/text/directory_facts.ts";
import {
	directoryAnd,
	directoryDirectCount,
	directoryGrantedNameNote,
	directoryLeaveAsk,
	directoryLeaveCommit,
	directoryLeaveDeletesRooms,
	directoryLeaveDoor,
	directoryLeaveInvitations,
	directoryLeaveNameGoesBack,
	directoryLeavePrivateRooms,
	directoryNothingOpen,
	directoryRetry,
	directoryRetrying,
	directoryRetryStop,
	directoryThisCloses,
} from "../../../lib/text/directory_card.ts";
import { useCommitments, useConfirmedAct } from "../behavior/commitment.tsx";
import { DIRECTORY_STANDING } from "../behavior/change_groups.ts";
import { standsIn } from "../state/operations/address.ts";
import { heldNickname } from "../state/joining/join_nick.ts";

/** What leaving costs, in the things a reader would miss. Counted rather than
 * described, because "your conversations" is exactly the wording that makes
 * somebody press it and then find out what it meant. */
function whatGoes(rooms: number, lines: number): string {
	const said: string[] = [];
	if (rooms > 0) said.push(directoryRoomsCount(rooms));
	if (lines > 0) said.push(directoryDirectCount(lines));
	if (said.length === 0) return directoryNothingOpen;
	return directoryThisCloses(said.join(directoryAnd));
}

export function DirectoryBody({ dir, name, rooms, lines, standing, open, askingLeave }: {
	dir: DirView;
	name: string;
	rooms: number;
	lines: number;
	standing: string;
	open: boolean;
	askingLeave: boolean;
}) {
	const canInteract = useSessionPermission("interactWorkspace");
	const app = useAppActs();
	const acts = useSessionActs();
	// Asked before it is done, and asked in this card rather than in one over it:
	// a dialog on top of a dialog is a shape neither the browser nor a screen
	// reader handles well, and the question belongs to the thing being described
	// anyway. Leaving from the title opens this card already asking when
	// something would be lost. Stay and the card's own Leave control still own
	// the local answer. Closing must not rewrite that answer, or the exit
	// transition would drop the question.
	const [asking, setAsking] = useState(askingLeave);
	// Reaching a directory can wait on the network, so the reader can stop it.
	const retry = useAsyncAction((signal) => acts.reachDirectory(dir.address, heldNickname(dir), { signal }));
	useEffect(() => {
		if (askingLeave) setAsking(true);
		else if (open) setAsking(false);
	}, [askingLeave, open]);
	const lost = useRoomsState(useShallow((state) => leavingLosesOn(state, dir.id)));
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const onPage = useRoomsState(({ activeKey, convs }) =>
		activeKey !== null && standsIn(activeKey, activeKey) && convs.get(activeKey)?.dir === dir.id
	);
	const leaving = useAsyncAction(
		() => acts.leaveDirectory(dir.id),
		useLateRefusal((why) => leaveRefused(name, why)),
	);
	return (
		<>
			{
				/* No label over the field: the heading above is the directory's name.
					    What the directory is sits in one well: the locator, its facts,
					    and the granted-name note are all one answer. */
			}
			<div className="group well">
				<CopyField
					id="dircardAddress"
					text={dir.address}
					label={factCopyAddressFor(name)}
				/>
				<DirectoryFacts dir={dir} rooms={rooms} />
				<p className="hint guidance">{directoryGrantedNameNote}</p>
			</div>
			{
				/* Where the reader stands on this one directory, in a well of its
					    own: it is the card's one thing the reader can change, so it does
					    not sit among the facts. Away is a thing you are on a server in
					    IRC, in every channel on it at once, and this is that answer,
					    one level in from the foot of the rail, which is about the reader
					    everywhere. */
			}
			<div className="group well">
				<div className="dircard-standing">
					<span>{memberStanding}</span>
					<StandingMenu
						id="dircardStanding"
						card={DIRECTORY_STANDING}
						own={dir.standing}
						effective={dir.standing ?? standing}
						follows="you"
						about={name}
						up
						onSay={(said) => acts.setDirStanding(dir.id, said)}
						disabled={!canInteract}
					/>
				</div>
			</div>

			{
				/* Leaving asks first, in the card, with what goes counted rather
						    than described: "your conversations" is exactly the wording
						    that makes somebody press it and then find out what it meant.
						    A × that would lose something lands on this same question. */
			}
			{canInteract && (asking
				? (
					<Confirm
						id="dircardLeaveSaid"
						label={directoryLeaveLabel(name)}
						say={[
							directoryLeaveAsk(name),
							whatGoes(rooms, lines),
							directoryLeaveNameGoesBack,
							lost.room && directoryLeaveDeletesRooms,
							lost.entry && directoryLeavePrivateRooms,
							lost.authority && leaveDropsAuthority,
							lost.invitation && directoryLeaveInvitations,
							lost.unsent && leaveDropsUnsent,
						].filter(Boolean).join(" ")}
						keep={directoryLeaveKeep}
						commit={directoryLeaveCommit}
						keepId="dircardLeaveStay"
						commitId="dircardLeave"
						busy={leaving.busy}
						waiting={confirmed.waiting}
						onKeep={() => {
							confirmed.withdraw();
							leaving.clear();
							setAsking(false);
							if (askingLeave) app.aboutDirectory(dir.id);
						}}
						onCommit={() =>
							commitments.request(
								() => leaving.run(),
								onPage
									? { act: confirmed.act, leaving: "everything" }
									: { act: confirmed.act, only: [DIRECTORY_STANDING] },
							)}
					/>
				)
				: (
					<div className="actions">
						{(dir.session === "disconnected" || retry.busy) && (
							<WorkingAction
								id="dircardRetry"
								busy={retry.busy}
								busyLabel={directoryRetrying}
								stopLabel={directoryRetryStop}
								onStop={retry.cancel}
								onClick={() => void retry.run()}
							>
								{directoryRetry}
							</WorkingAction>
						)}
						<Button
							id="dircardLeaveAsk"
							variant="quiet"
							disabled={retry.busy}
							onClick={() => {
								retry.clear();
								setAsking(true);
							}}
						>
							{directoryLeaveDoor}
						</Button>
					</div>
				))}
			{asking
				? leaving.why !== "" && <Said id="dircardLeaveWhy" kind="failure">{leaving.why}</Said>
				: retry.why !== "" && <Said kind="failure">{retry.why}</Said>}
		</>
	);
}
