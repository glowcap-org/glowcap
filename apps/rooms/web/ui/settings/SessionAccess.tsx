// Session access: the management controls this viewer holds. Issuing access,
// holding a pasted control, and managing one control each take a card of their
// own. The card holds the press under way on a row and which card is over it.
// The rows (`SessionAccessList.tsx`) load as it opens.
import { accessText as text } from "../../../lib/text/access.ts";
import { useState } from "react";
import { useSession, useSessionManagement } from "../session/context.tsx";
import type { HeldControl } from "../session/access/held_control.ts";
import { holdPress, rowPressed, type RowRefusals } from "../session/access/access_card.ts";
import { accessHoldRefused } from "../../../lib/text/session_settings.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart } from "../controls/Loading.tsx";
import { LinkCard } from "./LinkCard.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { useAccessLate } from "./access_press.ts";
import { HeldCard, useAccessDoor } from "./access_door.tsx";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { useServerGate } from "../state/use_state.ts";
import { linkNeedsServer } from "../rust/application.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";
import { useAsyncAction } from "../behavior/async_action.ts";

/** What a row does itself, without a card. A revoked access has nothing left to
 * manage, so its row forgets it, and losing nothing, it asks nothing. */
export type RowGesture = "reachAgain" | "save" | "forget";

/** A row's gesture, and the access it was pressed on. */
export interface Acting {
	readonly id: string;
	readonly gesture: RowGesture;
}

export const loadAccessList = kept(() => import("./SessionAccessList.tsx"));

const SessionAccessList = arriving(loadAccessList, (module) => module.SessionAccessList);

export function SessionAccessModal({ open, onClose }: { open: boolean; onClose(): void }) {
	const management = useSessionManagement();
	/** The last gesture pressed, and the row it was pressed on. */
	const [acting, setActing] = useState<Acting | null>(null);
	// Each row's last refused press, which its row shows by the rule
	// `rowRefused` keeps.
	const [refusals, setRefusals] = useState<RowRefusals>(new Map());
	const sayLate = useAccessLate(open);
	/** Run `gesture` on `control`'s row through the owner, keeping its answer. A
	 * fault the owner reported ends the row's action, which leaves it usable. */
	const row = useAsyncAction(async (signal, control: HeldControl, gesture: RowGesture) => {
		setActing({ id: control.id, gesture });
		setRefusals((prior) => rowPressed(prior, management, control, null));
		const refusal = await management.answer(control, () => management[gesture](control));
		if (!signal.aborted) setRefusals((prior) => rowPressed(prior, management, control, refusal));
		sayLate(control, refusal?.said ?? "");
	});
	const { door, opening, open: up, go, close, release } = useAccessDoor();
	return (
		<Submodal
			title={text.title}
			titleId="sessionAccessTitle"
			className="session-access-modal"
			open={open}
			onClose={onClose}
		>
			<p className="lead guidance">{text.sharingLead}</p>
			<LatePart what={text.title}>
				<SessionAccessList
					refusals={refusals}
					running={row.busy ? acting : null}
					press={(control, gesture) => void row.run(control, gesture)}
					go={go}
				/>
			</LatePart>
			{door != null && door.kind !== "hold" && (
				<HeldCard
					key={opening}
					door={door}
					open={up}
					onClose={close}
					onGone={release}
				/>
			)}
			{door?.kind === "hold" && <HoldControlModal key={opening} open={up} onClose={close} onExited={release} />}
		</Submodal>
	);
}

/** A pasted management control, held and saved on a card of its own. */
function HoldControlModal({ open, onClose, onExited }: { open: boolean; onClose(): void; onExited(): void }) {
	const { management } = useSession();
	const serverGate = useServerGate();
	const [uri, setUri] = useState("");
	const group = "settings-session-hold";
	const { save, settling } = useFormSave(
		async () => {
			try {
				// The answer stands until the person edits the link it answered.
				const failure = await holdPress(management, crypto.randomUUID(), uri);
				if (failure != null) return failure;
			} catch {
				// tolerant: the owner reported the fault, and the card stays usable.
				return;
			}
			setUri("");
			onClose();
			return;
		},
		accessHoldRefused,
		open,
	);
	useChangeGroup(group, {
		dirty: open && uri !== "",
		discard: () => {
			setUri("");
			save.clear();
		},
		settling,
	});
	const hold = () => {
		// The control is reached at the address its link names, so one this
		// browser cannot open on its own needs the Rooms server first.
		if (linkNeedsServer(uri.trim()) && serverGate(serverNeedAddress) == null) return;
		void save.run();
	};
	return (
		<LinkCard
			title={text.holdTitle}
			titleId="sessionHoldTitle"
			className="session-hold-modal"
			lead={text.holdLead}
			group={group}
			open={open}
			onExited={onExited}
			onClose={onClose}
			id="sessionControlUri"
			label={text.controlLink}
			hint={text.controlLinkHint}
			commit={text.holdControl}
			link={uri}
			onLink={(next) => {
				setUri(next);
				save.clear();
			}}
			save={save}
			onTake={hold}
		/>
	);
}
