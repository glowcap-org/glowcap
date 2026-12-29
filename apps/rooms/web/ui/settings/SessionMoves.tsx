// Moving this browser to another session, or off the one it is on.
//
// One question, and each answer is a line: what it is, and the act that takes
// it. No answer explains itself here, because every one of them explains
// itself in full a press later: the two cards lead with what they hold, and
// the others open the question that says what they cost.
//
// A saved workspace and an attached session open cards of their own, a list
// and a form. A new workspace is set up from the card that lists the saved
// ones, and asks nothing because this one stays saved. Leaving a shared
// session asks, because this browser needs its link to come back or everyone
// attached to it loses it.

import { useState } from "react";
import {
	sessionCapabilityLabel,
	sessionContinueLocally,
	sessionGoLocalSay,
	sessionLeaveLabel,
	sessionLocalCopyLabel,
	sessionStayAttached,
} from "../../../lib/text/settings_panels.ts";
import {
	sessionAttachAnotherTitle,
	sessionAttachAsk,
	sessionAttachCommit,
	sessionAttachHostingHint,
	sessionAttachHostingLead,
	sessionAttachLocalHint,
	sessionAttachLocalLead,
	sessionAttachSharedHint,
	sessionAttachSharedLead,
	sessionAttachTitle,
	sessionContinueLocallyAsk,
	sessionDetachAsk,
	sessionDetachBrowser,
	sessionLeaveHostingSay,
	sessionLeaveKeep,
	sessionLeaveSharedSay,
	sessionMoveAnother,
	sessionMoveRefused,
	sessionMovesTitle,
	sessionMoveThis,
	sessionMoveThisBrowser,
	sessionStopHosting,
	sessionStopHostingAsk,
} from "../../../lib/text/session_settings.ts";
import { Button } from "../Button.tsx";
import { EntryAct, EntryActs } from "../EntryAct.tsx";
import { Confirm } from "../Confirm.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { sessionCapabilityRefusal } from "../../../lib/text/failure.ts";
import { useOpenModal } from "../modal.ts";
import { useServerGate } from "../hooks.ts";
import { linkNeedsServer } from "../application.ts";
import { withSessionOffer } from "../session_offer.ts";
import { savedWorkspaceTitle, serverNeedAddress } from "../../../lib/text/session.ts";
import { browseWorkspaces } from "../../../lib/text/workspaces.ts";
import { Said } from "../Said.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { Submodal } from "../Submodal.tsx";
import { sharedRoomsSession } from "../../../lib/workspace_view.ts";
import { useRequestReload } from "./request_reload.ts";
import { useChangeGroup, useCommitments, useConfirmedAct } from "../commitment.tsx";
import { useFormSave } from "../form_save.ts";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Input } from "../Input.tsx";
import { WorkspaceChoiceModal } from "./WorkspaceChoice.tsx";

export function SessionMoves(
	{ sessionKind }: { sessionKind: "local" | "attached" | "hosted" },
) {
	const openModalFrom = useOpenModal();
	const browser = useRoomsBrowser();
	const requestReload = useRequestReload();
	const confirmed = useConfirmedAct();
	const [open, setOpen] = useState(false);
	const [workspacesOpen, setWorkspacesOpen] = useState(false);
	const [asking, setAsking] = useState<"leave" | "local-copy" | null>(null);
	// Each answer moves the whole browser, so one runs at a time and its
	// question stays up, busy, until the move lands or says why it did not.
	const move = useAsyncAction(async (_signal, act: () => Promise<string>) => {
		const why = await act();
		if (why === "") setAsking(null);
		return why;
	}, useLateRefusal(sessionMoveRefused));
	/** Open one question, or none. The last one's refusal goes with it. */
	const ask = (next: typeof asking) => {
		move.clear();
		confirmed.withdraw();
		setAsking(next);
	};
	const sharedSession = sessionKind === "attached" || sessionKind === "hosted";
	const hosting = sessionKind === "hosted";
	return (
		<>
			<h3 className="well-title overline" id="switchSessionLegend">{sessionMovesTitle}</h3>
			<div className="group well session-moves" role="group" aria-labelledby="switchSessionLegend">
				{asking === "local-copy"
					? (
						<Confirm
							label={sessionLocalCopyLabel}
							tone="primary"
							say={sessionGoLocalSay}
							keep={sessionStayAttached}
							commit={sessionContinueLocally}
							busy={move.busy}
							waiting={confirmed.waiting}
							onKeep={() => ask(null)}
							onCommit={() =>
								requestReload(() => move.run(() => browser.useLocalRoomsSession()), {
									act: confirmed.act,
								})}
						/>
					)
					: asking === "leave"
					? (
						<Confirm
							label={sessionLeaveLabel}
							say={hosting ? sessionLeaveHostingSay : sessionLeaveSharedSay}
							keep={sessionLeaveKeep}
							commit={hosting ? sessionStopHosting : sessionDetachBrowser}
							busy={move.busy}
							waiting={confirmed.waiting}
							onKeep={() => ask(null)}
							onCommit={() =>
								// A host keeps working from the session it stops sharing.
								requestReload(() =>
									move.run(() =>
										hosting ? browser.useLocalRoomsSession() : browser.leaveRoomsSession()
									), { act: confirmed.act })}
						/>
					)
					: (
						<>
							<EntryActs>
								<EntryAct
									name={savedWorkspaceTitle}
									id="sessionBrowseWorkspaces"
									act={browseWorkspaces}
									onClick={(event) =>
										openModalFrom(event.currentTarget, () => setWorkspacesOpen(true))}
								/>
								<EntryAct
									name={sessionMoveAnother}
									id="sessionAttachOpen"
									act={sessionAttachAsk}
									variant="primary"
									onClick={(event) =>
										openModalFrom(event.currentTarget, () => setOpen(true))}
								/>
								{sessionKind === "attached" && (
									<EntryAct
										name={sessionMoveThisBrowser}
										id="sessionLocalCopyAsk"
										act={sessionContinueLocallyAsk}
										onClick={() => ask("local-copy")}
									/>
								)}
								{sharedSession && (
									<EntryAct
										name={sessionMoveThis}
										id="sessionLeaveAsk"
										act={hosting ? sessionStopHostingAsk : sessionDetachAsk}
										onClick={() => ask("leave")}
									/>
								)}
							</EntryActs>
						</>
					)}
				{move.why !== "" && <Said kind="failure">{move.why}</Said>}
			</div>
			<WorkspaceChoiceModal hosting={hosting} open={workspacesOpen} onClose={() => setWorkspacesOpen(false)} />
			<AttachModal
				open={open}
				sharedSession={sharedSession}
				hosting={hosting}
				onClose={() => setOpen(false)}
			/>
		</>
	);
}

function AttachModal(
	{ open, sharedSession, hosting, onClose }: {
		open: boolean;
		sharedSession: boolean;
		hosting: boolean;
		onClose(): void;
	},
) {
	const browser = useRoomsBrowser();
	const serverGate = useServerGate();
	const commitments = useCommitments();
	const requestReload = useRequestReload();
	const [link, setLink] = useState("");
	const { save, settling } = useFormSave(
		async (candidate: string) => {
			const refusal = sessionCapabilityRefusal(candidate) || await browser.attachRoomsSession(candidate);
			if (refusal === "") setLink("");
			return refusal;
		},
		sessionMoveRefused,
		open,
	);
	useChangeGroup("settings-session-attach", {
		dirty: link !== "",
		discard: () => {
			setLink("");
			save.clear();
		},
		settling,
	});
	const submit = () => {
		if (save.busy) return;
		const candidate = link.trim();
		// A link no session has is refused where it was pasted, and the session's
		// own leaves the page and its drafts in place. Neither reloads.
		if (
			sessionCapabilityRefusal(candidate) !== "" ||
			sharedRoomsSession(browser.controllerSelection.getSnapshot())?.sturdyref === candidate
		) {
			void save.run(candidate);
			return;
		}
		// The session is reached at the address its link names, so a link this
		// browser cannot open on its own needs the Rooms server first. The
		// reload a chosen server takes lands on session choice with the link
		// filled in, the way a link that offers a session does.
		if (
			linkNeedsServer(candidate) &&
			serverGate(serverNeedAddress, () => withSessionOffer(new URL(location.href), candidate).hash) == null
		) {
			return;
		}
		requestReload(() => save.run(candidate), { except: ["settings-session-attach"] });
	};
	return (
		<Submodal
			title={sharedSession ? sessionAttachAnotherTitle : sessionAttachTitle}
			titleId="sessionAttachTitle"
			className="session-attach-modal"
			open={open}
			onClose={() => commitments.request(onClose, { only: ["settings-session-attach"] })}
		>
			<p className="lead guidance">
				{hosting ? sessionAttachHostingLead : sharedSession ? sessionAttachSharedLead : sessionAttachLocalLead}
			</p>
			<form
				className="group well"
				onSubmit={(event) => {
					event.preventDefault();
					submit();
				}}
			>
				<Field
					id="sharedSessionCapability"
					label={sessionCapabilityLabel}
					hint={hosting
						? sessionAttachHostingHint
						: sharedSession
						? sessionAttachSharedHint
						: sessionAttachLocalHint}
					said={save.why}
				>
					{(wiring) => (
						<Input
							id={wiring.id}
							{...addressField}
							value={link}
							busy={save.busy}
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							onChange={(event) => {
								setLink(event.currentTarget.value);
								save.clear();
							}}
							placeholder={sturdyrefPlaceholder}
						/>
					)}
				</Field>
				<div className="actions" data-fill>
					<Button
						id="sessionAttachGo"
						type="submit"
						size="large"
						busy={save.busy}
						disabled={link.trim() === ""}
					>
						{sessionAttachCommit}
					</Button>
				</div>
			</form>
		</Submodal>
	);
}
