// The rows of a held control's Manage card. Each reads what the card offers
// and the edit's answer from `access_card.ts`, and presses through the card.
import { PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { TextLine } from "../controls/TextLine.tsx";
import type { ReactNode } from "react";
import { accessLabelSaid, accessText as text, currentLabel, currentPermissions } from "../../../lib/text/access.ts";
import type { CardOffers } from "../session/access/access_card.ts";
import { grantIdentity, type GrantView, usableGrants } from "../session/access/access_powers.ts";
import type { EditIntent } from "../session/access/edit_state.ts";
import { type DescribedControl, knownLabel, OWN_CONTROL } from "../session/access/held_control.ts";
import { knownPermissions } from "./control_facts.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { accessLabelFits } from "../../../lib/limits.ts";
import { sessionTryNow } from "../../../lib/text/page.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { Input } from "../controls/Input.tsx";
import { Said } from "../controls/Said.tsx";
import { Switch } from "../controls/Switch.tsx";
import { AccessStatusTag } from "./AccessStatusTag.tsx";
import { permissionSummary } from "./PermissionFields.tsx";

/** Which press is running, so only that control turns busy while the rest of
 * the card waits on the one edit a control can hold. */
export type Running = EditIntent["kind"] | "recover" | "reapply" | "discard" | "reach";
/** What every row reads of the card. */
export interface RowProps {
	readonly control: DescribedControl;
	readonly offers: CardOffers;
	readonly running: Running | null;
	/** Whether the card takes no new change now. */
	readonly locked: boolean;
}

/** What the card says of the edit to `on`, beside that setting, with the way
 * on while the edit waits. */
export function EditAnswer({ control, offers, running, on, act }: RowProps & {
	on: EditIntent["kind"];
	act: { discard(): void; reapply(): void; checkAgain(): void };
}) {
	const answer = offers.answer;
	if (answer?.kind !== on) return null;
	// The card is sending this one now, and its control says so.
	if (offers.edit?.phase === "prepared" && running != null && running !== "discard") return null;
	if (!answer.open) return <Said kind={answer.tone}>{answer.said}</Said>;
	const conflict = offers.edit?.phase === "conflict" && control.state.grant != null;
	const busy = running != null;
	return (
		<div className="group">
			<Said kind="warning">{answer.said}</Said>
			{conflict && on === "label" && <p className="hint">{currentLabel(knownLabel(control))}</p>}
			{conflict && on === "policy" && (
				<p className="hint">{currentPermissions(permissionSummary(knownPermissions(control)))}</p>
			)}
			<div className="actions">
				{offers.discard && (
					<Button busy={running === "discard"} disabled={busy} variant="quiet" onClick={act.discard}>
						{text.discard}
					</Button>
				)}
				{offers.reapply && (
					<Button busy={running === "reapply"} disabled={busy} onClick={act.reapply}>{text.reapply}</Button>
				)}
				{offers.checkAgain && (
					<Button busy={running === "recover"} disabled={busy} onClick={act.checkAgain}>
						{text.recoverEdit}
					</Button>
				)}
			</div>
		</div>
	);
}

export function LabelRow({ control, running, locked, ended, label, setLabel, save, answer }: RowProps & {
	ended: boolean;
	label: string;
	setLabel(label: string): void;
	save(): void;
	answer: ReactNode;
}) {
	const editable = control.state.powers.editCeiling != null;
	return (
		<li className="entry">
			{ended ? <span className="entry-name">{text.label}</span> : (
				<form
					className="field-row"
					onSubmit={(event) => {
						event.preventDefault();
						save();
					}}
				>
					<Field id="sessionGrantLabel" label={text.label} said={accessLabelSaid(label)}>
						{(wiring) => (
							<Input
								id={wiring.id}
								value={label}
								placeholder={control.id === OWN_CONTROL ? text.ownControl : text.labelPlaceholder}
								busy={running === "label"}
								disabled={!editable || locked}
								aria-describedby={wiring.describedBy}
								aria-invalid={wiring.invalid}
								onChange={(event) => setLabel(event.currentTarget.value)}
							/>
						)}
					</Field>
					<Button
						type="submit"
						variant="quiet"
						size="large"
						busy={running === "label"}
						disabled={locked || !editable || label === knownLabel(control) || !accessLabelFits(label)}
					>
						{text.saveLabel}
					</Button>
				</form>
			)}
			{answer}
		</li>
	);
}

/** The switch between an access that works and a paused one, and what that
 * means for it. */
export function ActiveSwitch({ id, active, said, busy = false, disabled, onPress, children }: {
	id: string;
	active: boolean;
	said: string;
	busy?: boolean;
	disabled: boolean;
	onPress(): void;
	children?: ReactNode;
}) {
	const labelId = `${id}Label`;
	return (
		<li className="entry">
			<div className="switch-row">
				<span className="entry-name" id={labelId}>{text.activeLabel}</span>
				<Switch
					id={id}
					checked={active}
					label={text.activeLabel}
					aria-labelledby={labelId}
					busy={busy}
					disabled={disabled}
					onClick={onPress}
				/>
			</div>
			<TextLine guidance>{said}</TextLine>
			{children}
		</li>
	);
}

/** Whether the access is on, and the switch that pauses or resumes it. */
export function ActiveRow({ control, running, locked, status, press, answers }: RowProps & {
	status: GrantView["status"] | undefined;
	press(intent: EditIntent): void;
	answers: ReactNode;
}) {
	const powers = control.state.powers;
	if (status === "revoked") {
		return (
			<li className="entry">
				<div className="entry-head" data-one-line>
					<span className="entry-name">{text.statusLabel}</span>
					<AccessStatusTag status="revoked" />
				</div>
				{answers}
			</li>
		);
	}
	const active = status === "active";
	return (
		<ActiveSwitch
			id="sessionGrantActive"
			active={active}
			said={active ? text.activeSaid : text.pausedNowSaid}
			busy={running === "pause" || running === "resume"}
			disabled={locked || !(active ? powers.pause : powers.resume)}
			onPress={() => press({ kind: active ? "pause" : "resume" })}
		>
			{answers}
		</ActiveSwitch>
	);
}

export function RevokeRow({ running, locked, asking, setAsking, press, answer }: RowProps & {
	asking: boolean;
	setAsking(asking: boolean): void;
	press(intent: EditIntent): void;
	answer: ReactNode;
}) {
	return (
		<li className="entry">
			{asking
				? (
					<Confirm
						label={text.revokeConfirm}
						say={text.revokeSaid}
						keep={text.keep}
						commit={text.revoke}
						busy={running === "revoke"}
						onKeep={() => setAsking(false)}
						onCommit={() => press({ kind: "revoke" })}
					/>
				)
				: (
					<>
						<div className="entry-head" data-one-line>
							<span className="entry-name">{text.thisAccess}</span>
							<div className="actions">
								<Button variant="quiet" disabled={locked} onClick={() => setAsking(true)}>
									{text.revokeAsk}
								</Button>
							</div>
						</div>
						<TextLine guidance reveal>{text.revokeRowSaid}</TextLine>
					</>
				)}
			{answer}
		</li>
	);
}

/** Removing the access from this browser's list. One with nothing left to
 * manage goes at once, and any other asks first. One whose last change was
 * sent and never answered says that removing stops checking it. */
export function RemoveRow({ offers, running, ended, asking, setAsking, remove }: RowProps & {
	ended: boolean;
	asking: boolean;
	setAsking(asking: boolean): void;
	remove: { busy: boolean; run(): void };
}) {
	// While a press runs, every control on the card waits for it.
	const removal = running == null ? offers.removal : null;
	const say = offers.removeUnconfirmed ? `${text.removeUnconfirmedSaid} ${text.removeSaid}` : text.removeSaid;
	return (
		<li className="entry">
			{asking && !ended
				? (
					<Confirm
						label={text.removeConfirm}
						say={say}
						keep={text.keep}
						commit={text.forget}
						busy={remove.busy}
						onKeep={() => setAsking(false)}
						onCommit={remove.run}
					/>
				)
				: (
					<>
						<div className="entry-head" data-one-line>
							<span className="entry-name">{ended ? text.thisAccess : text.yourManagement}</span>
							<div className="actions">
								<Button
									key={ended ? "remove" : "ask"}
									data-arrival="rise"
									variant="quiet"
									busy={remove.busy}
									disabled={running != null || !offers.remove}
									aria-describedby={removal != null ? "sessionGrantRemoval" : undefined}
									onClick={() => ended ? remove.run() : setAsking(true)}
								>
									{ended ? text.remove : text.removeAsk}
								</Button>
							</div>
						</div>
						{removal != null
							? <p className="hint" id="sessionGrantRemoval">{refusalText(new LocalRefusal(removal))}</p>
							: <TextLine guidance>{ended ? text.endedSaid : text.removeRowSaid}</TextLine>}
					</>
				)}
		</li>
	);
}

/** The accesses made from this one that can still be used, a page at a
 * time. The list describes them and manages none, so the section appears
 * once it has a row to show, another page to read, or a first read long
 * enough to notice. A first page that did not land offers Try now
 * (`listingAgain`). */
export function DescendantsSection({ descendants, inspect }: {
	descendants: { rows: GrantView[]; cursor: Uint8Array | null } | null;
	inspect: { busy: boolean; refused: string | null; again: boolean; run(): void };
}) {
	const rows = descendants == null ? [] : usableGrants(descendants.rows);
	const more = descendants?.cursor ?? null;
	const slow = useProgress(descendants == null && inspect.busy, PRESENTATION.connection);
	const nothing = rows.length === 0 && more == null && inspect.refused == null && !inspect.again;
	if (nothing && !slow) return null;
	return (
		<>
			<h3 className="well-title overline" id="sessionGrantDescendantsTitle">{text.descendantsTitle}</h3>
			<div className="group well" role="group" aria-labelledby="sessionGrantDescendantsTitle">
				{descendants == null
					? slow && <p className="empty" role="status">{text.loadingDescendants}</p>
					: rows.length > 0 && (
						<ul className="entries">
							{rows.map((row) => (
								<li className="entry" key={grantIdentity(row)}>
									<div className="entry-head" data-one-line>
										<span className="entry-name">{row.label || text.unlabelled}</span>
										<AccessStatusTag status={row.effectiveStatus} />
									</div>
								</li>
							))}
						</ul>
					)}
				{rows.length > 0 && <TextLine guidance>{text.descriptive}</TextLine>}
				{inspect.refused != null && <Said kind="failure">{inspect.refused}</Said>}
				{(more != null || inspect.again) && (
					<div className="actions">
						<Button
							variant="quiet"
							busy={inspect.busy}
							onClick={inspect.run}
						>
							{more != null ? text.more : sessionTryNow}
						</Button>
					</div>
				)}
			</div>
		</>
	);
}
