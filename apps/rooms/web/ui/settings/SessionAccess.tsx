// Session access: the management controls this viewer holds, each a row with
// the doors it opens. Issuing access, holding a pasted control, and managing
// one control each take a card of their own.
import { managedAccessText as text, permissionLine } from "../../../lib/text/managed_access.ts";
import { useState, useSyncExternalStore } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import { described, type HeldControl, knownStatus, OWN_CONTROL, saved } from "../session/managed/held_control.ts";
import { controlName, knownPermissions } from "./control_facts.ts";
import { rowOffers } from "../session/managed/access_row.ts";
import { holdPress, rowPressed, type RowRefusals, rowRefused } from "../session/managed/access_card.ts";
import { sessionTryNow } from "../../../lib/text/page.ts";
import { accessHoldRefused } from "../../../lib/text/session_settings.ts";
import { permissionSummary } from "./PermissionFields.tsx";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { LinkForm } from "./LinkForm.tsx";
import { Submodal } from "../Submodal.tsx";
import { AccessStatusTag } from "./AccessStatusTag.tsx";
import { useAccessLate } from "./access_press.ts";
import { HeldCard, type Opening, useAccessDoor } from "./access_door.tsx";
import { useChangeGroup, useCommitments } from "../commitment.tsx";
import { useFormSave } from "../form_save.ts";
import { useServerGate } from "../hooks.ts";
import { linkNeedsServer } from "../application.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";
import { useAsyncAction } from "../async_action.ts";

/** The row's one-line account of what its access allows, when this viewer knows. */
const rowSaid = (control: HeldControl): string | null =>
	control.id === OWN_CONTROL
		? text.ownSaid
		: knownStatus(control) === "revoked"
		? text.endedSaid
		: (described(control) && control.state.grant != null) || control.committed?.permissions != null
		? permissionLine(permissionSummary(knownPermissions(control)))
		: null;

/** What a row does itself, without a card. A revoked access has nothing left to
 * manage, so its row forgets it, and losing nothing, it asks nothing. */
type RowGesture = "reachAgain" | "save" | "forget";

export function SessionAccessModal({ open, onClose }: { open: boolean; onClose(): void }) {
	const { management } = useManagedSession();
	useSyncExternalStore(management.subscribe, management.getVersion, management.getVersion);
	/** The last gesture pressed, and the row it was pressed on. */
	const [acting, setActing] = useState<{ id: string; gesture: RowGesture } | null>(null);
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
			<h3 className="well-title overline" id="sessionControlsTitle">{text.heldTitle}</h3>
			<div className="group well" role="group" aria-labelledby="sessionControlsTitle">
				{management.held.length === 0 && <p className="empty">{text.noControl}</p>}
				<ul className="entries">
					{management.held.map((control) => (
						<AccessRow
							key={control.id}
							control={control}
							refused={rowRefused(refusals, management, control)}
							running={row.busy && acting?.id === control.id ? acting.gesture : null}
							waiting={row.busy}
							press={(gesture) => void row.run(control, gesture)}
							go={go}
						/>
					))}
					<li className="entry">
						<div className="entry-head" data-one-line>
							<span className="entry-name">{text.holdRow}</span>
							<div className="actions">
								<Button
									id="sessionHoldOpen"
									variant="quiet"
									onClick={(event) => go(event, { kind: "hold" })}
								>
									{text.holdAsk}
								</Button>
							</div>
						</div>
					</li>
				</ul>
			</div>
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

/** One held control and the buttons that can work on it now. */
function AccessRow({ control, refused, running, waiting, press, go }: {
	control: HeldControl;
	/** The answer to a press on this row that was refused. */
	refused: string | null;
	/** This row's gesture under way. */
	running: RowGesture | null;
	/** Whether any row's gesture is under way. */
	waiting: boolean;
	press(gesture: RowGesture): void;
	go(event: { currentTarget: HTMLElement }, opening: Opening): void;
}) {
	const { management } = useManagedSession();
	const offers = rowOffers(management, control);
	const { manage, share } = offers;
	const hint = rowSaid(control);
	return (
		<li className="entry">
			<div className="entry-head" data-one-line>
				<span className="entry-name">{controlName(control, text)}</span>
				<AccessStatusTag status={knownStatus(control)} />
				{!saved(control) && <span className="tag" data-tone="warn">{text.notSaved}</span>}
				<div className="actions">
					{offers.tryNow && (
						<Button
							variant="quiet"
							busy={running === "reachAgain"}
							disabled={waiting}
							onClick={() => press("reachAgain")}
						>
							{sessionTryNow}
						</Button>
					)}
					{offers.save && (
						<Button
							variant="quiet"
							busy={running === "save"}
							disabled={waiting}
							onClick={() => press("save")}
						>
							{text.saveControl}
						</Button>
					)}
					{manage != null
						? (
							<Button
								key="manage"
								variant="quiet"
								onClick={(event) => go(event, { kind: "manage", control: manage })}
							>
								{text.manage}
							</Button>
						)
						: offers.remove && (
							<Button
								key="remove"
								variant="quiet"
								busy={running === "forget"}
								disabled={waiting}
								onClick={() => press("forget")}
							>
								{text.remove}
							</Button>
						)}
					{share != null && (
						<Button onClick={(event) => go(event, { kind: "issue", control: share.control })}>
							{share.kind === "resume" ? text.issuePendingAsk : text.issueAsk}
						</Button>
					)}
				</div>
			</div>
			{offers.failure != null && <Said kind="failure">{offers.failure}</Said>}
			{refused != null && <Said kind="failure">{refused}</Said>}
			{hint != null && <p className="hint guidance">{hint}</p>}
		</li>
	);
}

/** A pasted management control, held and saved on a card of its own. */
function HoldControlModal({ open, onClose, onExited }: { open: boolean; onClose(): void; onExited(): void }) {
	const { management } = useManagedSession();
	const serverGate = useServerGate();
	const commitments = useCommitments();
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
		<Submodal
			title={text.holdTitle}
			titleId="sessionHoldTitle"
			className="session-hold-modal"
			open={open}
			onExited={onExited}
			onClose={() => commitments.request(onClose, { only: [group] })}
		>
			<p className="lead guidance">{text.holdLead}</p>
			<LinkForm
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
		</Submodal>
	);
}
