// Explicit re-entry after one room's authority or reachability ended.

import { useState } from "react";
import {
	recoveryInvitationEndedAway,
	recoveryInvitationEndedListed,
	recoveryInvitationEndedUnheard,
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryNewInvitationArrives,
	recoveryPrivateNeedsLink,
	recoveryPrivateRetry,
	recoveryPublicRetry,
} from "../../../lib/text/settings.ts";
import {
	recoveryRejoinByName,
	recoveryRestoring,
	recoveryRetrySaved,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../../lib/text/settings.ts";
import { Button } from "../Button.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import type { RoomConv } from "../conversation.ts";
import { roomInvitationEnded, roomJoinUncertain, spentInvitationPath } from "../store/rooms.ts";
import { useChangeGroup, useCommitSettling } from "../commitment.tsx";
import { Said } from "../Said.tsx";
import { composerRetryJoining, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Input } from "../Input.tsx";
import { failureSaid, LocalRefusal } from "../../../lib/text/failure.ts";
import { directoryRetry, directoryRetrying, roomRecoveryNotYours } from "../../../lib/text/conversation.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { useRoomJoinPress } from "../room_join_press.ts";
import { useDirectoryRetry } from "../directory_retry.ts";
import { directoryName } from "../text.ts";

export function RoomRecovery({ conv, blocked }: { conv: RoomConv; blocked: boolean }) {
	const press = useRoomJoinPress(conv);
	const permitted = useSessionPermission("interactWorkspace");
	const dir = useRoomsState((state) => state.dirs.get(conv.dir));
	const home = useRoomsState((state) => state.homeDirectory);
	const reconnect = useDirectoryRetry(dir);
	const [link, setLink] = useState("");
	const [said, setSaid] = useState("");
	const commit = useCommitSettling();
	// A row that asks to join is under way, unless its join waits for this
	// card: one whose outcome is unknown is retried as it stands, and one whose
	// invitation was spent takes a new link.
	const uncertain = roomJoinUncertain(conv);
	const spent = roomInvitationEnded(conv);
	const waiting = uncertain || spent;
	// A spent invitation is replaced by the room's name when its directory's
	// listing offers it, and otherwise by a pasted room link or a new
	// invitation. Until that listing is read, the card waits and takes nothing,
	// and while the directory is disconnected it offers to connect it, since
	// the listing cannot arrive before then.
	const path = spent ? spentInvitationPath(conv, dir) : null;
	const takesLink = conv.held || path === "link";
	// A press here or in the composer is busy until its join has run, and a
	// row that asks to join is busy while it does.
	const pending = press.busy || (conv.reconnect === "requested" && !waiting);
	useChangeGroup(`room-recovery:${conv.key}`, {
		dirty: link !== "",
		discard: () => {
			if (press.busy) throw new LocalRefusal("room-recovery-busy");
			setLink("");
			setSaid("");
		},
		settling: commit.current,
	});
	const recover = () => {
		if (pending) return;
		const answered = press.join(takesLink ? link : undefined);
		if (answered == null) return;
		commit.begin();
		setSaid("");
		void answered.then((refused) => {
			setSaid(refused);
			if (refused === "") setLink("");
		}).finally(() => commit.finish());
	};
	// A reader whose link cannot act in this session is told what happened and
	// who can act, with no press or field they could not use.
	if (!permitted) {
		return (
			<>
				<h3 className="well-title overline" id="convcardRecoveryTitle">{roomRecoveryTitle}</h3>
				<div className="group well" role="group" aria-labelledby="convcardRecoveryTitle">
					<p className="hint">
						{conv.membershipWait != null
							? failureSaid(conv.membershipWait, roomRecoveryNotYours)
							: roomRecoveryNotYours}
					</p>
				</div>
			</>
		);
	}
	return (
		<>
			<h3 className="well-title overline" id="convcardRecoveryTitle">{roomRecoveryTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardRecoveryTitle">
				<p className="hint">
					{path === "name"
						? recoveryInvitationEndedListed
						: path === "away"
						? recoveryInvitationEndedAway(directoryName(conv.dir, home))
						: path === "unheard"
						? recoveryInvitationEndedUnheard
						: waiting
						? conv.membershipIssue
						: conv.held
						? conv.linkToken == null ? recoveryPrivateNeedsLink : recoveryPrivateRetry
						: conv.reconnect != null
						? recoveryLinkRevoked
						: recoveryPublicRetry}
				</p>
				{path === "link" && <p className="hint">{recoveryNewInvitationArrives}</p>}
				{takesLink && (
					<Field
						id="convcardRecoveryLink"
						label={recoveryLinkLabel}
						said={said}
					>
						{(wiring) => (
							<Input
								id={wiring.id}
								value={link}
								onChange={(event) => {
									setLink(event.currentTarget.value);
									setSaid("");
								}}
								{...addressField}
								placeholder={sturdyrefPlaceholder}
								aria-describedby={wiring.describedBy}
								aria-invalid={wiring.invalid}
								disabled={blocked || pending}
							/>
						)}
					</Field>
				)}
				{path === "away" && (
					<div className="actions">
						<Button
							id="convcardRecoveryDirectoryRetry"
							busy={reconnect.busy}
							busyLabel={directoryRetrying}
							disabled={blocked}
							onClick={() => {
								if (!reconnect.busy) void reconnect.press.run();
							}}
						>
							{directoryRetry}
						</Button>
					</div>
				)}
				{path === "away" && reconnect.press.why !== "" && <Said kind="failure">{reconnect.press.why}</Said>}
				{path !== "away" && (
					<div className="actions">
						<Button
							id="convcardRecoverRoom"
							busy={pending}
							disabled={blocked || path === "unheard" ||
								(link.trim() === "" && takesLink && (spent || (!uncertain && conv.linkToken == null)))}
							onClick={recover}
						>
							{pending
								? recoveryRestoring
								: uncertain && link.trim() === ""
								? composerRetryJoining
								: takesLink
								? link.trim() === "" && conv.linkToken != null && !spent
									? recoveryRetrySaved
									: recoveryUseCurrent
								: recoveryRejoinByName}
						</Button>
					</div>
				)}
				{!takesLink && said !== "" && <Said kind="failure">{said}</Said>}
			</div>
		</>
	);
}
