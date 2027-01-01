// The workspaces to choose from and the two ways on. The card around them
// (`WorkspaceChoice.tsx`) holds what is chosen and a deletion under way.
import type { ComponentProps } from "react";
import { Button } from "../controls/Button.tsx";
import { Said } from "../controls/Said.tsx";
import { separateWorkspace } from "../../../lib/text/saved_workspaces.ts";
import { resumeWorkspace, workspaceDeleteBlocked } from "../../../lib/text/workspaces.ts";
import { useWorkspaceChoiceFocus, WorkspaceChoices } from "../setup/WorkspaceChoices.tsx";

const focusSeparate = () => document.getElementById("workspaceChoiceSeparate")?.focus();

type Rows = ComponentProps<typeof WorkspaceChoices>;

export function WorkspaceChoiceForm(
	{
		options,
		selected,
		resumable,
		deleting,
		blocked,
		refused,
		onSelect,
		onSettled,
		beginDelete,
		onBlocked,
		onOpen,
	}: Pick<Rows, "options" | "selected" | "onSelect" | "onSettled" | "beginDelete" | "onBlocked"> & {
		/** The chosen workspace, when this tab can move to it. */
		resumable: string | null;
		deleting: boolean;
		/** Whether another tab is holding the deletion up. */
		blocked: boolean;
		refused: string;
		/** Move to a workspace, or to a separate one. */
		onOpen(id: string | null): void;
	},
) {
	const focus = useWorkspaceChoiceFocus<HTMLDivElement>(focusSeparate, deleting);
	return (
		<div className="group well" {...focus}>
			<WorkspaceChoices
				labelledBy="workspaceChoiceTitle"
				options={options}
				selected={selected}
				disabled={deleting}
				onSelect={onSelect}
				onSettled={onSettled}
				beginDelete={beginDelete}
				onBlocked={onBlocked}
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
					onClick={() => onOpen(null)}
				>
					{separateWorkspace}
				</Button>
				<Button
					id="workspaceChoiceResume"
					variant="primary"
					disabled={deleting || resumable == null}
					onClick={() => {
						if (resumable != null) onOpen(resumable);
					}}
				>
					{resumeWorkspace}
				</Button>
			</div>
		</div>
	);
}
