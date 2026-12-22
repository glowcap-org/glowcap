// Explicit re-entry after one room's authority or reachability ended.

import { useState } from "react";
import {
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryPrivateNeedsLink,
	recoveryPrivateRetry,
	recoveryPublicRetry,
	recoverySpentListed,
} from "../../../lib/text/settings.ts";
import {
	recoveryRejoinByName,
	recoveryRestoring,
	recoveryRetrySaved,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../../lib/text/settings.ts";
import { composerJoinRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { Button } from "../Button.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useAsyncAction } from "../async_action.ts";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import type { RoomConv } from "../conversation.ts";
import { roomInvitationEnded, roomJoinUncertain, spentInvitationListed } from "../store/rooms.ts";
import { useRoomsState } from "../hooks.ts";
import { useChangeGroup, useCommitSettling } from "../commitment.tsx";
import { Said } from "../Said.tsx";
import { composerRetryJoining, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Input } from "../Input.tsx";
import { LocalRefusal } from "../../../lib/text/failure.ts";

export function RoomRecovery({ conv, blocked }: { conv: RoomConv; blocked: boolean }) {
	const session = useRoomsSession();
	const [link, setLink] = useState("");
	const commit = useCommitSettling();
	// A row that asks to join is under way, unless its join waits for this
	// card: one whose outcome is unknown is retried as it stands, and one whose
	// invitation was spent takes a new link.
	const uncertain = roomJoinUncertain(conv);
	const spent = roomInvitationEnded(conv);
	// A spent invitation has one way on: by name when the directory lists the
	// name as open to join, and by a new link otherwise.
	const byName = useRoomsState((state) => spentInvitationListed(conv, state.dirs.get(conv.dir)));
	const linked = spent ? !byName : conv.held;
	const waiting = uncertain || spent;
	const recover = useAsyncAction(async () => {
		commit.begin();
		let refused = true;
		try {
			const why = await session.recoverRoom(conv.key, linked ? link : undefined);
			refused = why !== "";
			if (!refused) setLink("");
			return why;
		} finally {
			commit.finish(refused);
		}
	}, useLateRefusal((why) => composerJoinRefused(conv.id, why)));
	const said = recover.why;
	const pending = recover.busy || (conv.reconnect === "requested" && !waiting);
	useChangeGroup(`room-recovery:${conv.key}`, {
		dirty: link !== "",
		discard: () => {
			if (recover.busy) throw new LocalRefusal("room-recovery-busy");
			setLink("");
			recover.clear();
		},
		settling: commit.current,
	});
	return (
		<>
			<h3 className="well-title overline" id="convcardRecoveryTitle">{roomRecoveryTitle}</h3>
			<form
				className="group well"
				aria-labelledby="convcardRecoveryTitle"
				onSubmit={(event) => {
					event.preventDefault();
					if (!pending) void recover.run();
				}}
			>
				<p className="hint">
					{byName
						? recoverySpentListed
						: waiting
						? conv.membershipIssue
						: conv.held
						? conv.linkToken == null ? recoveryPrivateNeedsLink : recoveryPrivateRetry
						: conv.reconnect != null
						? recoveryLinkRevoked
						: recoveryPublicRetry}
				</p>
				{linked && (
					<Field id="convcardRecoveryLink" label={recoveryLinkLabel} said={said}>
						{(wiring) => (
							<Input
								id={wiring.id}
								value={link}
								onChange={(event) => {
									setLink(event.currentTarget.value);
									recover.clear();
								}}
								{...addressField}
								placeholder={sturdyrefPlaceholder}
								aria-describedby={wiring.describedBy}
								aria-invalid={wiring.invalid}
								busy={pending}
								disabled={blocked}
							/>
						)}
					</Field>
				)}
				<div className="actions">
					<Button
						id="convcardRecoverRoom"
						type="submit"
						busy={pending}
						disabled={blocked ||
							(!uncertain && linked && (spent || conv.linkToken == null) && link.trim() === "")}
					>
						{pending
							? recoveryRestoring
							: uncertain && link.trim() === ""
							? composerRetryJoining
							: linked
							? link.trim() === "" && conv.linkToken != null && !spent
								? recoveryRetrySaved
								: recoveryUseCurrent
							: recoveryRejoinByName}
					</Button>
				</div>
				{!linked && said !== "" && <Said kind="failure">{said}</Said>}
			</form>
		</>
	);
}
