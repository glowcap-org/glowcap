// Explicit re-entry after one room's authority or reachability ended.

import { useState } from "react";
import {
	recoveryLinkLabel,
	recoveryLinkRevoked,
	recoveryLinkRevokedListed,
	recoveryLinkRevokedManaged,
	recoveryPrivateNeedsLink,
	recoveryPrivateSaved,
	recoveryRejoinByName,
	recoverySpentListed,
	recoveryUseCurrent,
	roomRecoveryTitle,
} from "../../../lib/text/conversation_card.ts";
import {
	cannotSendNotInRoom,
	conversationJoiningRoom,
	conversationRoomDirectoryAway,
} from "../../../lib/text/conversation.ts";
import { composerJoinRefused, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { useJoinWait } from "../controls/ActionFeedback.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { Button } from "../controls/Button.tsx";
import { useSessionActs } from "../session/acts.ts";
import { Field } from "../controls/Field.tsx";
import { addressField } from "../behavior/field.ts";
import { joinStop, type RoomConv, roomIssue } from "../state/chat/conversation.ts";
import { endedEntranceListed, roomEntranceEnded, roomWay } from "../state/rooms/rooms.ts";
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
	// A room with no way in left has one way on: by name when the directory
	// lists the name as open to join, and by a new link otherwise.
	const byName = useRoomsState((state) => endedEntranceListed(conv, state.dirs.get(conv.dir)));
	const linked = roomEntranceEnded(conv) ? !byName : conv.held;
	const { save: recover, settling } = useFormSave(async () => {
		const why = await acts.recoverRoom(conv.key, linked ? link : undefined);
		if (why === "") setLink("");
		return why;
	}, (why) => composerJoinRefused(conv.id, why));
	const said = recover.why;
	// Rooms goes back into a room by itself, after its link is replaced for one,
	// so the way back is offered once that has taken too long or cannot work. A
	// link already typed keeps the form in place.
	const returning = conv.membership.state === "joining";
	const overdue = useProgress(returning, PRESENTATION.connection);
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
	if (returning && !overdue && link === "") {
		return <p className="hint" role="status">{away ? conversationRoomDirectoryAway : conversationJoiningRoom}</p>;
	}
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
						? conv.entrance ? recoverySpentListed : recoveryLinkRevokedListed
						: joining
						? conversationJoiningRoom
						: away
						? conversationRoomDirectoryAway
						: !conv.entrance
						? conv.managerToken == null ? recoveryLinkRevoked : recoveryLinkRevokedManaged
						: joinStop(conv) != null
						? roomIssue(conv)
						: !conv.held
						? cannotSendNotInRoom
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
								: byName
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
