// Opening another workspace this browser keeps, from the one this tab has
// open. The list is session setup's, so a workspace reads the same in both.
// Choosing one pins it for this tab and reloads once, straight into it. A
// separate workspace starts at session setup. The one open now stays saved, so
// neither asks first.

import { useEffect, useRef, useState } from "react";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart } from "../controls/Loading.tsx";
import { useChangeGroup, useCommitments, useCommitSettling } from "../behavior/commitment.tsx";
import { useSayLate } from "../behavior/late_refusal.ts";
import { Submodal } from "../controls/Submodal.tsx";
import { workspaceDeleteRefused } from "../../../lib/text/session_settings.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { savedWorkspaceOptions } from "../../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle } from "../../../lib/text/session.ts";
import { savedWorkspacesHint } from "../../../lib/text/workspaces.ts";
import { chooseWorkspace, lastWorkspace, pinnedWorkspace } from "../session/workspace/workspace_choice.ts";
import { useWorkspaceInventory } from "../session/workspace/saved_workspaces.ts";
import { useRequestReload } from "../behavior/request_reload.ts";

const loadChoiceForm = kept(() => import("./WorkspaceChoiceForm.tsx"));

const WorkspaceChoiceForm = arriving(loadChoiceForm, (module) => module.WorkspaceChoiceForm);

export function WorkspaceChoiceModal({ open, onClose }: { open: boolean; onClose(): void }) {
	const requestReload = useRequestReload();
	const { inventory: choices, settled } = useWorkspaceInventory(open);
	const here = pinnedWorkspace();
	const [chosen, setChosen] = useState<string | null>(null);
	const [deleting, setDeleting] = useState(false);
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
			<LatePart what={savedWorkspaceTitle}>
				<WorkspaceChoiceForm
					options={options}
					selected={selected}
					resumable={target != null && target.id !== here ? target.id : null}
					deleting={deleting}
					blocked={blocked}
					refused={refused}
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
					onOpen={choose}
				/>
			</LatePart>
		</Submodal>
	);
}
