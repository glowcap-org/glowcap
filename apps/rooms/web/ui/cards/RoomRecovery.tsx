// Explicit re-entry after one room's authority or reachability ended.

import { useState } from "react";
import {
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryPrivateNeedsLink,
	recoveryPrivateSaved,
	recoveryRejoinByName,
	recoverySpentListed,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../../lib/text/conversation_card.ts";
import { conversationJoiningRoom, conversationRoomDirectoryAway } from "../../../lib/text/conversation.ts";
import { composerJoinRefused, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { useJoinWait } from "../controls/ActionFeedback.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { Button } from "../controls/Button.tsx";
import { useSessionActs } from "../session/acts.ts";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { joinStop, type RoomConv, roomIssue } from "../state/chat/conversation.ts";
import { roomInvitationEnded, roomWay, spentInvitationListed } from "../state/rooms/rooms.ts";
import { useRoomPlace, useRoomsState } from "../state/use_state.ts";
import { ROOM_PRESS } from "../content/text.ts";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { Said } from "../controls/Said.tsx";
import { Input } from "../controls/Input.tsx";

export function RoomRecovery({ conv, blocked }: { conv: RoomConv; blocked: boolean }) {
	const acts = useSessionActs();
	const [link, setLink] = useState("");
	const place = useRoomPlace(conv);
	const way = place == null ? null : roomWay(place);
	const joining = way === "joining";
	const away = way === "away";
	const spent = roomInvitationEnded(conv);
	// A spent invitation has one way on: by name when the directory lists the
	// name as open to join, and by a new link otherwise.
	const byName = useRoomsState((state) => spentInvitationListed(conv, state.dirs.get(conv.dir)));
	const linked = spent ? !byName : conv.held;
	// Going in without a new link. A link its reader had was revoked when no
	// join stopped, so a public room is found by its name alone.
	const named = byName || (!conv.held && way === "join" && joinStop(conv) == null);
	const { save: recover, settling } = useFormSave(async () => {
		const why = await acts.recoverRoom(conv.key, linked ? link : undefined);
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
					if (!pending && !away && !(again && wait.holds())) void recover.run();
				}}
			>
				<p className="hint">
					{byName
						? recoverySpentListed
						: joining
						? conversationJoiningRoom
						: away
						? conversationRoomDirectoryAway
						: joinStop(conv) != null
						? roomIssue(conv)
						: !conv.held
						? recoveryLinkRevoked
						: conv.linkToken == null
						? recoveryPrivateNeedsLink
						: recoveryPrivateSaved}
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
				{way !== "away" && (
					<div className="actions">
						<Button
							id="convcardRecoverRoom"
							type="submit"
							busy={pending}
							aria-disabled={again && wait.seconds > 0 || undefined}
							disabled={blocked || (again && way === "access" && !byName)}
						>
							{pending
								? ROOM_PRESS.joining
								: !again || (way === "access" && !byName)
								? recoveryUseCurrent
								: named
								? recoveryRejoinByName
								: ROOM_PRESS[way ?? "join"]}
						</Button>
					</div>
				)}
				{again && !pending && wait.said}
				{!linked && said !== "" && <Said kind="failure">{said}</Said>}
			</form>
		</>
	);
}
