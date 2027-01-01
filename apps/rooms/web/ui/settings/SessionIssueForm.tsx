// What the New access card says and asks. The card around it
// (`SessionIssue.tsx`) holds the share under way and the presses on it.
import { TextLine } from "../controls/TextLine.tsx";
import {
	accessLabelSaid,
	accessText as text,
	editWords,
	issueLead,
	issueWords,
	sharingWords,
} from "../../../lib/text/access.ts";
import { useState } from "react";
import { canTryNow, type DescribedControl } from "../session/access/held_control.ts";
import { controlName, publishesHere } from "./control_facts.ts";
import { SHARE_GROUP } from "../behavior/change_groups.ts";
import type { shareGestures } from "../session/access/access_card.ts";
import type { cardAction, PendingIssue, ShareTerms } from "../session/access/share_state.ts";
import { editableUnder } from "../session/access/access_powers.ts";
import type { RoomsPermission } from "../../../lib/generated/session_content_data.ts";
import { Button } from "../controls/Button.tsx";
import { Allowance, allowanceFits, allowanceOf, answerAllowing, NO_ALLOWANCE } from "../controls/Allowance.tsx";
import { ActiveSwitch } from "./SessionGrantRows.tsx";
import { CopyField } from "../controls/Copy.tsx";
import { Field } from "../controls/Field.tsx";
import { Said } from "../controls/Said.tsx";
import { PermissionFields, permissionRefusal } from "./PermissionFields.tsx";
import { type CeilingAnswer, ceilingOf, CeilingQuestion, NO_CEILING } from "./CeilingQuestion.tsx";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { Input } from "../controls/Input.tsx";
import { accessLabelFits } from "../../../lib/limits.ts";
import { MAX_SHARING_DEPTH } from "../../../lib/generated/application_data.ts";

/** You keep the control issuance returns, so by default it can change the new
 * access as far as yours could, and issue nothing beneath it. */
const startingCeilings = (control: DescribedControl): { editCeiling: CeilingAnswer; issueCeiling: CeilingAnswer } => ({
	editCeiling: editableUnder(control.state.powers) == null ? NO_CEILING : { mode: "all", custom: [] },
	issueCeiling: NO_CEILING,
});
/** A kept limit as the answer that grants exactly it. */
const answerOf = (ceiling: readonly RoomsPermission[] | null): CeilingAnswer =>
	ceiling == null ? NO_CEILING : { mode: "custom", custom: [...ceiling] };
/** What a share under way was prepared with, as its form shows it. */
const shownTerms = (terms: ShareTerms) => ({
	label: terms.label,
	permissions: [...terms.permissions],
	paused: terms.paused,
	depth: answerAllowing(terms.depth),
	ceilings: { editCeiling: answerOf(terms.powers.editCeiling), issueCeiling: answerOf(terms.powers.issueCeiling) },
	delegable: terms.powers.delegateControl,
});

/** The waiting text, which names why the card's main button is off. */
const WAITING = "sessionIssueWaiting";

/** Whether closing the card drops work only the card holds: a form it has
 * not sent. A press under way, and any share it starts, is kept by
 * management whether or not the card is up, so closing over one takes
 * effect at once. */
export function holdsUnsent(busy: boolean, issue: PendingIssue | null, changed: boolean): boolean {
	return !busy && issue == null && changed;
}

export function SessionIssueForm(
	{ control, source, issue, action, open, busy, refused, gestures, act, onDiscard, onDone }: {
		/** The access the card was opened on. */
		control: DescribedControl;
		/** The one a share under way was started from, or `control`. */
		source: DescribedControl;
		/** The share under way, or null while the form is still being filled in. */
		issue: PendingIssue | null;
		/** What the card's main button does now. */
		action: ReturnType<typeof cardAction>;
		open: boolean;
		busy: boolean;
		/** Why the last press was refused. */
		refused: string | null;
		gestures: ReturnType<typeof shareGestures>;
		/** Run one press, and hold the card's buttons until it ends. */
		act(press: () => Promise<void>): Promise<void>;
		/** Forget the last refusal, as the form's answers are dropped. */
		onDiscard(): void;
		onDone(): void;
	},
) {
	const [label, setLabel] = useState("");
	const [permissions, setPermissions] = useState<RoomsPermission[]>(["observeWorkspace"]);
	const [starting] = useState(() => startingCeilings(control));
	const [ceilings, setCeilings] = useState(starting);
	const [paused, setPaused] = useState(false);
	const [depth, setDepth] = useState(NO_ALLOWANCE);
	const locked = busy || issue != null;
	// A share waiting on a source this page cannot reach goes on once the
	// source's own row reaches it again, and its card says so.
	const waiting = !action.ready;
	// A share with nothing left to do, or one the connection ended, says so
	// here, and closing the card ends it.
	const done = action.kind === "done";
	const link = issue?.phase === "committed" ? issue.link : null;
	useChangeGroup(SHARE_GROUP, {
		dirty: open && holdsUnsent(
			busy,
			issue,
			label !== "" || paused || depth.mode !== "none" || permissions.length !== 1 ||
				permissions[0] !== "observeWorkspace" || ceilings.editCeiling.mode !== starting.editCeiling.mode ||
				ceilings.issueCeiling.mode !== starting.issueCeiling.mode,
		),
		discard: () => {
			if (busy) throw new LocalRefusal("access-issuance-busy");
			setLabel("");
			setPermissions(["observeWorkspace"]);
			setCeilings(starting);
			setPaused(false);
			setDepth(NO_ALLOWANCE);
			onDiscard();
		},
	});
	const submit = () =>
		act(() =>
			gestures.goOn(permissions, label, paused, allowanceOf(depth), {
				editCeiling: ceilingOf(ceilings.editCeiling, permissions, editableUnder(source.state.powers)),
				issueCeiling: ceilingOf(
					ceilings.issueCeiling,
					permissions,
					source.state.powers.issueCeiling?.permissions,
				),
			})
		);
	// A share under way shows what it was prepared with, the values it sends.
	const shown = issue == null
		? {
			label,
			permissions,
			paused,
			depth,
			ceilings,
			delegable: source.state.powers.delegateControl === true,
		}
		: shownTerms(issue.terms);
	const delegable = shown.delegable;
	return (
		<>
			{issue?.phase !== "committed" && <p className="lead guidance">{issueLead(controlName(source))}</p>}
			{issue?.phase === "committed"
				? (
					<div className="group well">
						<Said kind="success">{text.committedIssue}</Said>
						{link != null && <CopyField text={link} label={text.copyAccess} />}
						<TextLine guidance>
							{link != null ? text.copyAccessOnce : text.issueLinkPending}
						</TextLine>
						{link != null && publishesHere(source) && <TextLine guidance>{text.issuedHere}</TextLine>}
						{done && delegable && issue.made.kind === "held" && (
							<TextLine guidance>{text.manageIssued}</TextLine>
						)}
						{!done && (
							<div className="actions">
								<Button
									busy={busy}
									disabled={waiting}
									aria-describedby={waiting ? WAITING : undefined}
									onClick={() => void submit()}
								>
									{text.recoverReturned}
								</Button>
							</div>
						)}
					</div>
				)
				: (
					<form
						id="sessionIssueForm"
						className="session-issue-form"
						onSubmit={(event) => {
							event.preventDefault();
							void submit();
						}}
					>
						<div className="group well">
							<ul className="entries option-rows">
								<li className="entry">
									<Field
										id="sessionAccessLabel"
										label={text.label}
										said={accessLabelSaid(shown.label)}
									>
										{(wiring) => (
											<Input
												id={wiring.id}
												value={shown.label}
												busy={busy}
												disabled={locked}
												placeholder={text.labelPlaceholder}
												aria-describedby={wiring.describedBy}
												aria-invalid={wiring.invalid}
												onChange={(event) => setLabel(event.currentTarget.value)}
											/>
										)}
									</Field>
								</li>
								<ActiveSwitch
									id="sessionIssueActive"
									active={!shown.paused}
									said={shown.paused ? text.issuePausedSaid : text.issueActiveSaid}
									disabled={locked}
									onPress={() => setPaused(!paused)}
								/>
							</ul>
						</div>
						<h3 className="well-title overline" id="sessionIssuePermissionsTitle">
							{text.permissionsTitle}
						</h3>
						<div className="group well" role="group" aria-labelledby="sessionIssuePermissionsTitle">
							<PermissionFields
								value={shown.permissions}
								ceiling={source.state.powers.issueCeiling?.permissions ?? []}
								busy={busy}
								disabled={locked}
								onChange={setPermissions}
							/>
						</div>
						{/* Sharing it further and changing it later start from safe answers, so they stay folded. */}
						<details className="disclosure fold" data-align="center">
							<summary>
								{text.powers}
								<span className="disclosure-said">{text.advancedSaid}</span>
							</summary>
							<div className="group well">
								<Allowance
									id="sessionSharingDepth"
									label={text.depth}
									words={sharingWords}
									answer={shown.depth}
									max={MAX_SHARING_DEPTH}
									busy={busy}
									disabled={locked}
									onChange={setDepth}
								/>
								{delegable && (
									<>
										<CeilingQuestion
											label={text.editPolicy}
											words={editWords}
											answer={shown.ceilings.editCeiling}
											permissions={shown.permissions}
											available={editableUnder(source.state.powers)}
											busy={busy}
											disabled={locked}
											onChange={(answer) => setCeilings({ ...ceilings, editCeiling: answer })}
										/>
										<CeilingQuestion
											label={text.issueAccess}
											words={issueWords}
											answer={shown.ceilings.issueCeiling}
											permissions={shown.permissions}
											available={source.state.powers.issueCeiling?.permissions}
											busy={busy}
											disabled={locked}
											onChange={(answer) => setCeilings({ ...ceilings, issueCeiling: answer })}
										/>
									</>
								)}
							</div>
						</details>
					</form>
				)}
			{issue == null && (delegable
				? <TextLine guidance reveal>{text.issuancePolicy}</TextLine>
				: <Said kind="warning">{text.noDelegation}</Said>)}
			{waiting && (
				<Said kind="warning" id={WAITING}>
					{canTryNow(source) ? text.issueSourceUnreached : text.issueSourceGone}
				</Said>
			)}
			{busy && <Said kind="warning">{text.issueAnswerPending}</Said>}
			<IssueReply failure={refused ?? ""} issue={issue} />
			{
				/* Each act is its own element. Done finishes the issuance inside its click,
			    and a reused element would become Create before the click's default
			    action ran, submitting the form a second time. */
			}
			<div className="actions" data-fill>
				{done
					? (
						<Button
							key="done"
							size="large"
							onClick={onDone}
						>
							{text.done}
						</Button>
					)
					: action.kind === "review"
					? (
						<Button
							key="review"
							size="large"
							busy={busy}
							onClick={() => void act(gestures.review)}
						>
							{text.reviewIssuer}
						</Button>
					)
					: action.kind === "recover"
					? (
						<Button
							key="recover"
							size="large"
							busy={busy}
							disabled={waiting}
							aria-describedby={waiting ? WAITING : undefined}
							onClick={() => void submit()}
						>
							{text.recoverIssue}
						</Button>
					)
					// A share prepared but never sent is sent by the same press.
					: action.kind === "create" && (
						<Button
							key="create"
							type="submit"
							form="sessionIssueForm"
							size="large"
							busy={busy}
							disabled={waiting || permissionRefusal(shown.permissions) !== "" ||
								!accessLabelFits(shown.label) ||
								!allowanceFits(shown.depth, MAX_SHARING_DEPTH)}
							aria-describedby={waiting ? WAITING : undefined}
						>
							{text.create}
						</Button>
					)}
			</div>
		</>
	);
}

/** A failure from the current gesture takes precedence over the held outcome. */
export function IssueReply({ failure, issue }: {
	failure: string;
	issue: Pick<PendingIssue, "phase" | "reason"> | null;
}) {
	const explanation = failure || issue?.reason;
	if (!explanation) return null;
	const warning = failure === "" && (issue?.phase === "uncertain" || issue?.phase === "conflict");
	return <Said kind={warning ? "warning" : "failure"} copies>{explanation}</Said>;
}
