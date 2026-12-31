// Moving this browser to another session, or off the one it is on.
//
// One question, and each answer is a line: what it is, and the act that takes
// it. No answer explains itself here, because every one of them explains
// itself in full a press later: the two cards lead with what they hold, and
// the others open the question that says what they cost.
//
// A saved workspace and an attached session open cards of their own, a list
// and a form. A new workspace is set up from the card that lists the saved
// ones, and asks nothing because this one stays saved. Leaving a session kept
// elsewhere asks, because this browser needs its link to come back.

import { useState } from "react";
import {
	sessionAttachAnotherTitle,
	sessionAttachAsk,
	sessionAttachCommit,
	sessionAttachLocalHint,
	sessionAttachLocalLead,
	sessionAttachSharedHint,
	sessionAttachSharedLead,
	sessionAttachTitle,
	sessionCapabilityLabel,
	sessionContinueLocally,
	sessionContinueLocallyAsk,
	sessionDetachAsk,
	sessionDetachBrowser,
	sessionGoLocalSay,
	sessionLeaveKeep,
	sessionLeaveLabel,
	sessionLeaveSharedSay,
	sessionLocalCopyLabel,
	sessionMoveAnother,
	sessionMoveRefused,
	sessionMovesTitle,
	sessionMoveThis,
	sessionMoveThisBrowser,
	sessionStayAttached,
} from "../../../lib/text/session_settings.ts";
import { SESSION_ATTACH_GROUP } from "./change_groups.ts";
import { EntryAct, EntryActs } from "../controls/EntryAct.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { sessionCapabilityRefusal } from "../../../lib/text/session_link.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { useServerGate } from "../hooks.ts";
import { linkNeedsServer } from "../application.ts";
import { withSessionOffer } from "../rooms/session_offer.ts";
import { savedWorkspaceTitle, serverNeedAddress } from "../../../lib/text/session.ts";
import { browseWorkspaces } from "../../../lib/text/workspaces.ts";
import { Said } from "../controls/Said.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { LinkForm } from "./LinkForm.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { useRequestReload } from "./request_reload.ts";
import { useChangeGroup, useCommitments, useConfirmedAct } from "../behavior/commitment.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { WorkspaceChoiceModal } from "./WorkspaceChoice.tsx";

export function SessionMoves({ attached }: { attached: boolean }) {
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
							say={sessionLeaveSharedSay}
							keep={sessionLeaveKeep}
							commit={sessionDetachBrowser}
							busy={move.busy}
							waiting={confirmed.waiting}
							onKeep={() => ask(null)}
							onCommit={() =>
								requestReload(() => move.run(() => browser.leaveRoomsSession()), {
									act: confirmed.act,
								})}
						/>
					)
					: (
						<EntryActs>
							<EntryAct
								name={savedWorkspaceTitle}
								id="sessionBrowseWorkspaces"
								act={browseWorkspaces}
								onClick={(event) => openModalFrom(event.currentTarget, () => setWorkspacesOpen(true))}
							/>
							<EntryAct
								name={sessionMoveAnother}
								id="sessionAttachOpen"
								act={sessionAttachAsk}
								variant="primary"
								onClick={(event) => openModalFrom(event.currentTarget, () => setOpen(true))}
							/>
							{attached && (
								<>
									<EntryAct
										name={sessionMoveThisBrowser}
										id="sessionLocalCopyAsk"
										act={sessionContinueLocallyAsk}
										onClick={() => ask("local-copy")}
									/>
									<EntryAct
										name={sessionMoveThis}
										id="sessionLeaveAsk"
										act={sessionDetachAsk}
										onClick={() => ask("leave")}
									/>
								</>
							)}
						</EntryActs>
					)}
				{move.why !== "" && <Said kind="failure">{move.why}</Said>}
			</div>
			<WorkspaceChoiceModal open={workspacesOpen} onClose={() => setWorkspacesOpen(false)} />
			<AttachModal open={open} attached={attached} onClose={() => setOpen(false)} />
		</>
	);
}

function AttachModal(
	{ open, attached, onClose }: {
		open: boolean;
		attached: boolean;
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
	useChangeGroup(SESSION_ATTACH_GROUP, {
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
		const current = browser.controllerSelection.getSnapshot();
		// A link no session has is refused where it was pasted, and the session's
		// own leaves the page and its drafts in place. Neither reloads.
		if (
			sessionCapabilityRefusal(candidate) !== "" ||
			(current.kind === "attached" && current.sturdyref === candidate)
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
		requestReload(() => save.run(candidate), { except: [SESSION_ATTACH_GROUP] });
	};
	return (
		<Submodal
			title={attached ? sessionAttachAnotherTitle : sessionAttachTitle}
			titleId="sessionAttachTitle"
			className="session-attach-modal"
			open={open}
			onClose={() => commitments.request(onClose, { only: [SESSION_ATTACH_GROUP] })}
		>
			<p className="lead guidance">
				{attached ? sessionAttachSharedLead : sessionAttachLocalLead}
			</p>
			<LinkForm
				id="sharedSessionCapability"
				commitId="sessionAttachGo"
				label={sessionCapabilityLabel}
				hint={attached ? sessionAttachSharedHint : sessionAttachLocalHint}
				commit={sessionAttachCommit}
				link={link}
				onLink={(next) => {
					setLink(next);
					save.clear();
				}}
				save={save}
				onTake={submit}
			/>
		</Submodal>
	);
}
