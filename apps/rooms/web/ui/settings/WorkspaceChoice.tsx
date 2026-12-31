// Opening another workspace this browser keeps, from the one this tab has
// open. The list is session setup's, so a workspace reads the same in both.
// Choosing one pins it for this tab and reloads once, straight into it. A
// separate workspace starts at session setup. The one open now stays saved, so
// neither asks first.

import { useEffect, useRef, useState } from "react";
import { Button } from "../controls/Button.tsx";
import { useChangeGroup, useCommitments, useCommitSettling } from "../behavior/commitment.tsx";
import { useSayLate } from "../behavior/late_refusal.ts";
import { Submodal } from "../controls/Submodal.tsx";
import { Said } from "../controls/Said.tsx";
import { workspaceDeleteRefused } from "../../../lib/text/session_settings.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { savedWorkspaceOptions, separateWorkspace } from "../../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle } from "../../../lib/text/session.ts";
import { resumeWorkspace, savedWorkspacesHint, workspaceDeleteBlocked } from "../../../lib/text/workspaces.ts";
import { chooseWorkspace, lastWorkspace, pinnedWorkspace } from "../session/workspace/workspace_choice.ts";
import { useWorkspaceChoiceFocus, WorkspaceChoices } from "../setup/WorkspaceChoices.tsx";
import { useWorkspaceInventory } from "../session/workspace/saved_workspaces.ts";
import { useRequestReload } from "../behavior/request_reload.ts";

export function WorkspaceChoiceModal({ open, onClose }: { open: boolean; onClose(): void }) {
	const requestReload = useRequestReload();
	const { inventory: choices, settled } = useWorkspaceInventory(open);
	const here = pinnedWorkspace();
	const [chosen, setChosen] = useState<string | null>(null);
	const [deleting, setDeleting] = useState(false);
	const focusSeparate = () => document.getElementById("workspaceChoiceSeparate")?.focus();
	const focus = useWorkspaceChoiceFocus<HTMLDivElement>(focusSeparate, deleting);
	const [blocked, setBlocked] = useState(false);
	const [refused, setRefused] = useState("");
	const waited = useRef(false);
	// A deletion the browser holds up can end after this dialog closes.
	const sayLate = useSayLate(open);
	const commitments = useCommitments();
	const settlement = useCommitSettling();
	const group = "settings-workspace-deletion";
	useChangeGroup(group, { dirty: false, discard: () => {}, settling: settlement.current });
	useEffect(() => {
		if (!open) return;
		setChosen(null);
		setRefused("");
	}, [open]);
	const options = savedWorkspaceOptions(
		choices.ids,
		lastWorkspace(),
		here,
		choices.held,
		choices.dataGaps,
		choices.deleting,
	);
	const selected = chosen ?? here ?? undefined;
	const target = options.find((option) => option.id === selected && option.available);
	// A room or Operations address belongs to the workspace it was opened in,
	// so either move opens at the front.
	const choose = (id: string | null) =>
		requestReload(() => {
			const failure = chooseWorkspace(id, true);
			setRefused(failure ? refusalText(failure) : "");
		});
	return (
		<Submodal
			title={savedWorkspaceTitle}
			titleId="workspaceChoiceTitle"
			className="workspace-choice-modal"
			open={open}
			onClose={() => commitments.request(onClose, { only: [group] })}
		>
			<p className="lead guidance">{savedWorkspacesHint}</p>
			<div className="group well" {...focus}>
				<WorkspaceChoices
					labelledBy="workspaceChoiceTitle"
					options={options}
					selected={selected}
					disabled={deleting}
					onSelect={(id) => {
						setChosen(id);
						setRefused("");
					}}
					onSettled={(id, refusal) => {
						const deleted = refusal === "";
						settled(id, deleted);
						if (deleted) setChosen((prior) => prior === id ? null : prior);
						else {
							// The row says one that was not held up, while it is drawn.
							if (waited.current) setRefused(refusal);
							sayLate(refusal, workspaceDeleteRefused);
						}
						setDeleting(false);
						setBlocked(false);
						settlement.finish(!deleted);
					}}
					beginDelete={() => {
						if (settlement.current() != null || deleting) return false;
						waited.current = false;
						setRefused("");
						settlement.begin();
						setDeleting(true);
						return true;
					}}
					onBlocked={() => {
						waited.current = true;
						setBlocked(true);
						settlement.finish();
					}}
					reportInRow={false}
					focusAfterDelete={focusSeparate}
				/>
				{blocked && <Said kind="warning">{workspaceDeleteBlocked}</Said>}
				<Said kind="failure">{refused}</Said>
				<div className="actions">
					<Button
						id="workspaceChoiceSeparate"
						variant="quiet"
						disabled={deleting}
						onClick={() => choose(null)}
					>
						{separateWorkspace}
					</Button>
					<Button
						id="workspaceChoiceResume"
						variant="primary"
						disabled={deleting || target == null || target.id === here}
						onClick={() => {
							if (target != null) choose(target.id);
						}}
					>
						{resumeWorkspace}
					</Button>
				</div>
			</div>
		</Submodal>
	);
}
