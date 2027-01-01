// The accesses this viewer holds, each a row with the doors it opens. The card
// around them (`SessionAccess.tsx`) holds the press under way on one.
import { accessText as text, permissionLine } from "../../../lib/text/access.ts";
import { useSession, useSessionManagement } from "../session/context.tsx";
import { described, type HeldControl, knownStatus, OWN_CONTROL, saved } from "../session/access/held_control.ts";
import { controlName, knownPermissions } from "./control_facts.ts";
import { rowOffers } from "../session/access/access_row.ts";
import { type RowRefusals, rowRefused } from "../session/access/access_card.ts";
import { sessionTryNow } from "../../../lib/text/page.ts";
import { permissionSummary } from "./PermissionFields.tsx";
import { Button } from "../controls/Button.tsx";
import { Said } from "../controls/Said.tsx";
import { AccessStatusTag } from "./AccessStatusTag.tsx";
import type { Opening } from "./access_door.tsx";
import type { Acting, RowGesture } from "./SessionAccess.tsx";

/** The row's one-line account of what its access allows, when this viewer knows. */
const rowSaid = (control: HeldControl): string | null =>
	control.id === OWN_CONTROL
		? text.ownSaid
		: knownStatus(control) === "revoked"
		? text.endedSaid
		: (described(control) && control.state.grant != null) || control.committed?.permissions != null
		? permissionLine(permissionSummary(knownPermissions(control)))
		: null;

export function SessionAccessList({ refusals, running, press, go }: {
	/** Each row's last refused press. */
	refusals: RowRefusals;
	/** The gesture under way. */
	running: Acting | null;
	press(control: HeldControl, gesture: RowGesture): void;
	go(event: { currentTarget: HTMLElement }, opening: Opening): void;
}) {
	const management = useSessionManagement();
	return (
		<>
			<h3 className="well-title overline" id="sessionControlsTitle">{text.heldTitle}</h3>
			<div className="group well" role="group" aria-labelledby="sessionControlsTitle">
				{management.held.length === 0 && <p className="empty">{text.noControl}</p>}
				<ul className="entries">
					{management.held.map((control) => (
						<AccessRow
							key={control.id}
							control={control}
							refused={rowRefused(refusals, management, control)}
							running={running?.id === control.id ? running.gesture : null}
							waiting={running != null}
							press={(gesture) => press(control, gesture)}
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
		</>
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
	const { management } = useSession();
	const offers = rowOffers(management, control);
	const { manage, share } = offers;
	const hint = rowSaid(control);
	return (
		<li className="entry">
			<div className="entry-head" data-one-line>
				<span className="entry-name">{controlName(control)}</span>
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
