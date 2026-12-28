// The manager-owned public membership offer for one room.

import { Button } from "../Button.tsx";
import { Icon, type IconName } from "../icons.tsx";
import { useWhileRunning } from "../presentation.ts";
import { Said } from "../Said.tsx";
import { nextRoomPreset, type RoomPolicy, type RoomPreset, roomPreset } from "../room_policy.ts";
import {
	accessClosing,
	accessModerated,
	accessModeratedSaid,
	accessModerating,
	accessOpening,
	accessOpenSaid,
	accessPrivate,
	accessPrivateSaid,
	accessTitle,
	accessToModerated,
	accessToOpen,
	accessToPrivate,
} from "../../../lib/text/conversation_card.ts";
import { accessOpen } from "../../../lib/text/conversation.ts";

interface PresetFace {
	label: string;
	icon: IconName;
	description: string;
	/** The change that gives a room this access, and that change on its way. */
	take: string;
	taking: string;
}

function roomPresetFace(preset: RoomPreset): PresetFace {
	if (preset === "moderated") {
		return {
			label: accessModerated,
			icon: "observer",
			description: accessModeratedSaid,
			take: accessToModerated,
			taking: accessModerating,
		};
	}
	if (preset === "private") {
		return {
			label: accessPrivate,
			icon: "lock",
			description: accessPrivateSaid,
			take: accessToPrivate,
			taking: accessClosing,
		};
	}
	return {
		label: accessOpen,
		icon: "group",
		description: accessOpenSaid,
		take: accessToOpen,
		taking: accessOpening,
	};
}

/** Who this room offers membership to, as its own titled well: what it is now,
 * what that means, and the way to change it. Its own section rather than a
 * paragraph inside the manager's, because a reader asking who can get in is not
 * asking about the capability that administers the room, and the manager's own
 * acts belong under the manager's own name. */
export function RoomAccessControl({ policy, busy, disabled, said, onChange }: {
	policy: RoomPolicy;
	busy: boolean;
	disabled: boolean;
	/** A refusal from the last change, kept with the control it answered. */
	said?: string;
	onChange(preset: RoomPreset): void;
}) {
	const preset = roomPreset(policy);
	const face = roomPresetFace(preset);
	// The room keeps the access it has until its directory says otherwise: a
	// reader told early that it is private could post what they would not.
	// Only the button says what was asked for, and goes on saying it when the
	// new access lands ahead of the answer.
	const next = useWhileRunning(nextRoomPreset(preset), busy);
	const change = roomPresetFace(next);
	return (
		<>
			<h3 className="well-title overline" id="convcardRoomAccessTitle">{accessTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardRoomAccessTitle">
				{
					/* The standing that is set now leads the well, the way the archive
				    peer's name leads its own. The icon marks that standing. The
				    button below names the access it would give. */
				}
				<div className="entry-head" aria-live="polite">
					<Icon name={face.icon} size={16} />
					<span className="entry-name" id="convcardRoomAccessStanding">{face.label}</span>
				</div>
				<p className="hint guidance">{face.description}</p>
				<div className="actions">
					<Button
						id="convcardRoomPolicy"
						variant="quiet"
						busy={busy}
						busyLabel={change.taking}
						disabled={disabled}
						onClick={() => onChange(next)}
					>
						{change.take}
					</Button>
				</div>
				{said !== undefined && said !== "" && <Said kind="failure">{said}</Said>}
			</div>
		</>
	);
}
