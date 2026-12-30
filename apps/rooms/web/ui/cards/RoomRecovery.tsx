// Explicit re-entry after one room's authority or reachability ended.

import { useState } from "react";
import {
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryPrivateNeedsLink,
	recoveryPrivateRetry,
	recoveryPublicRetry,
	recoveryRejoinByName,
	recoveryRestoring,
	recoveryRetrySaved,
	recoverySpentListed,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../../lib/text/conversation_card.ts";
import {
	composerJoin,
	composerJoinRefused,
	composerRetryJoining,
	sturdyrefPlaceholder,
} from "../../../lib/text/controls.ts";
import { useJoinWait } from "../ActionFeedback.tsx";
import { useFormSave } from "../form_save.ts";
import { Button } from "../Button.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { type RoomConv, roomIssue } from "../conversation.ts";
import { roomInvitationEnded, roomJoiningNow, roomJoinStopped, spentInvitationListed } from "../store/rooms.ts";
import { useRoomsState } from "../hooks.ts";
import { PHASE_SAID } from "../text.ts";
import { useChangeGroup } from "../commitment.tsx";
import { Said } from "../Said.tsx";
import { Input } from "../Input.tsx";

export function RoomRecovery({ conv, blocked }: { conv: RoomConv; blocked: boolean }) {
	const session = useRoomsSession();
	const [link, setLink] = useState("");
	// A join that stopped is retried as it stands, and one whose invitation was
	// spent takes a new link. One waiting on a directory that is away has
	// nothing to press until it is back.
	const joining = useRoomsState((state) => roomJoiningNow(conv, state.dirs));
	const away = conv.membership.state === "joining" && !joining;
	const stopped = roomJoinStopped(conv);
	const nameless = useRoomsState((state) => (state.dirs.get(conv.dir)?.nick ?? "") === "");
	const spent = roomInvitationEnded(conv);
	// A spent invitation has one way on: by name when the directory lists the
	// name as open to join, and by a new link otherwise.
	const byName = useRoomsState((state) => spentInvitationListed(conv, state.dirs.get(conv.dir)));
	const linked = spent ? !byName : conv.held;
	const waiting = stopped || spent;
	const { save: recover, settling } = useFormSave(async () => {
		const why = await session.recoverRoom(conv.key, linked ? link : undefined);
		if (why === "") setLink("");
		return why;
	}, (why) => composerJoinRefused(conv.id, why));
	const said = recover.why;
	// A link typed here is another way in, so a wait on the room holds the rest.
	const wait = useJoinWait(conv.dir, conv.id);
	const again = !linked || link.trim() === "";
	const pending = recover.busy || joining;
	useChangeGroup(`room-recovery:${conv.key}`, {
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
						? roomIssue(conv)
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
						disabled={blocked || away ||
							(!stopped && linked && (spent || conv.linkToken == null) && link.trim() === "")}
					>
						{pending
							? recoveryRestoring
							: away
							? PHASE_SAID.disconnected
							: stopped && link.trim() === ""
							? nameless ? composerJoin : composerRetryJoining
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
