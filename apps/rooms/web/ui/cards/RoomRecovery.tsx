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
import { useJoinWait } from "../ActionFeedback.tsx";
import { useFormSave } from "../form_save.ts";
import { Button } from "../Button.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import type { RoomConv } from "../conversation.ts";
import { roomInvitationEnded, roomJoinUncertain, spentInvitationListed } from "../store/rooms.ts";
import { useRoomsState } from "../hooks.ts";
import { useChangeGroup } from "../commitment.tsx";
import { Said } from "../Said.tsx";
import { composerRetryJoining, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Input } from "../Input.tsx";

export function RoomRecovery({ conv, blocked }: { conv: RoomConv; blocked: boolean }) {
	const session = useRoomsSession();
	const [link, setLink] = useState("");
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
	const { save: recover, settling } = useFormSave(async () => {
		const why = await session.recoverRoom(conv.key, linked ? link : undefined);
		if (why === "") setLink("");
		return why;
	}, (why) => composerJoinRefused(conv.id, why));
	const said = recover.why;
	// A link typed here is another way in, so a wait on the room holds the rest.
	const wait = useJoinWait(conv.dir, conv.id);
	const again = !linked || link.trim() === "";
	const pending = recover.busy || (conv.reconnect === "requested" && !waiting);
	useChangeGroup(`room-recovery:${conv.key}`, {
		onConversation: true,
		// A link typed before the room was listed is on no field to look at.
		dirty: linked && link !== "",
		discard: () => {
			setLink("");
			recover.clear();
		},
		settling,
	});
	return (
		<>
			<h3 className="well-title overline" id="convcardRecoveryTitle">{roomRecoveryTitle}</h3>
			<form
				className="group well"
				aria-labelledby="convcardRecoveryTitle"
				onSubmit={(event) => {
					event.preventDefault();
					if (!pending && !(again && wait.holds())) void recover.run();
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
						aria-disabled={again && wait.seconds > 0 || undefined}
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
				{again && !pending && wait.said}
				{!linked && said !== "" && <Said kind="failure">{said}</Said>}
			</form>
		</>
	);
}
