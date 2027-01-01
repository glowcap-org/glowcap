import { TextLine } from "../controls/TextLine.tsx";
import { useLayoutEffect, useState } from "react";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { Said } from "../controls/Said.tsx";
import { failureSaid, refusalText } from "../../../lib/text/failure.ts";
import { savedWorkspaceOptions, separateWorkspace } from "../../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle } from "../../../lib/text/session.ts";
import {
	resumeWorkspace,
	savedWorkspaceHint,
	savedWorkspacesHint,
	selectedWorkspaceRemoved,
} from "../../../lib/text/workspaces.ts";
import { Button } from "../controls/Button.tsx";
import { Icon } from "../controls/icons.tsx";
import { chooseWorkspace, lastWorkspace } from "../session/workspace/workspace_choice.ts";
import { useWorkspaceInventory, type WorkspaceInventory } from "../session/workspace/saved_workspaces.ts";
import { useWorkspaceChoiceFocus, WorkspaceChoices } from "./WorkspaceChoices.tsx";
import type { SavedWorkspaceControls } from "./SessionSetup.tsx";

function focusSetupWorkspaceAction(): void {
	document.querySelector<HTMLElement>("#sessionUseLocal:not(:disabled), #sessionSetupCapability:not(:disabled)")
		?.focus();
}

export function SetupWorkspaceRows({ pin, recoveryError, contended, heldHere, onDeleted, controls }: {
	pin: string | null;
	recoveryError: string;
	contended: boolean;
	heldHere(): string | null;
	onDeleted(id: string): void;
	controls: SavedWorkspaceControls;
}) {
	const { inventory, settled } = useWorkspaceInventory(true);
	return (
		<SavedWorkspaces
			choices={inventory}
			settled={(id, deleted) => {
				if (deleted) onDeleted(id);
				settled(id, deleted);
			}}
			here={heldHere()}
			pin={pin}
			initialError={recoveryError}
			contended={contended}
			{...controls}
		/>
	);
}

export function SavedWorkspaces(
	{
		choices: saved,
		settled,
		here,
		pin,
		initialError,
		contended = false,
		disabled,
		primary,
		beginDelete,
		finishDelete,
		onWorkspaceState,
		openSeparate,
	}:
		& SavedWorkspaceControls
		& {
			choices: WorkspaceInventory;
			settled(id: string, deleted: boolean): void;
			here: string | null;
			pin: string | null;
			initialError: string;
			contended?: boolean;
		},
) {
	const focus = useWorkspaceChoiceFocus<HTMLElement>(focusSetupWorkspaceAction, disabled);
	const [error, setError] = useState("");
	const [recovered, setRecovered] = useState(false);
	const choices = saved.ids;
	const unreadable = useRoomsState((state) => state.savedSessionUnreadable);
	const store = useRoomsStore();
	const options = savedWorkspaceOptions(
		choices,
		lastWorkspace(),
		here,
		saved.held,
		saved.dataGaps,
		saved.deleting,
	);
	const [chosen, setChosen] = useState(pin);
	const selected = chosen == null
		? options.find((option) => option.available)
		: options.find((option) => option.id === chosen);
	const resumable = selected?.available === true && selected.id !== here && !(unreadable && selected.id === pin);
	const lockedElsewhere = (id: string) => id !== here && saved.held.has(id) && !saved.deleting.has(id);
	const pinHeld = pin != null && lockedElsewhere(pin);
	const pinUnavailable = !recovered && pin != null && pin !== here &&
		(saved.ready ? !options.some((candidate) => candidate.id === pin && candidate.available) : contended);
	const selectionRemoved = saved.ready && chosen != null && selected == null;
	useLayoutEffect(() => onWorkspaceState({ resumable, pinUnavailable }), [
		onWorkspaceState,
		resumable,
		pinUnavailable,
	]);
	const recovery = !recovered && (here == null || here !== pin) && (!contended || !saved.ready || pinHeld)
		? initialError
		: "";
	const said = error !== ""
		? error
		: recovery !== ""
		? recovery
		: pinHeld || (choices.length > 0 && choices.every(lockedElsewhere))
		? failureSaid("workspace-already-open")
		: selectionRemoved
		? selectedWorkspaceRemoved
		: "";
	// With nothing left to resume and nothing to recover, the card leaves.
	if (choices.length === 0 && said === "") return null;
	const choose = (id: string) => {
		const refused = chooseWorkspace(id);
		if (refused) setError(refusalText(refused));
	};
	return (
		<section className="launch session-setup-choice" aria-labelledby="savedWorkspaceTitle" {...focus}>
			<span className="launch-mark" aria-hidden="true">
				<Icon name="session" size={20} />
			</span>
			<div className="launch-copy">
				<h2 className="launch-title" id="savedWorkspaceTitle">{savedWorkspaceTitle}</h2>
				{choices.length > 0 && (
					<TextLine guidance>{choices.length > 1 ? savedWorkspacesHint : savedWorkspaceHint}</TextLine>
				)}
			</div>
			{choices.length > 0 && (
				<div className="field-stack">
					<WorkspaceChoices
						labelledBy="savedWorkspaceTitle"
						options={options}
						selected={selected?.id}
						disabled={disabled}
						onSelect={setChosen}
						onSettled={(id, refusal) => {
							const deleted = refusal === "";
							settled(id, deleted);
							if (deleted) {
								setChosen((prior) => prior === id ? null : prior);
								if (id === pin) {
									setRecovered(true);
									setError("");
									store.set({ savedSessionUnreadable: false });
								}
							}
							finishDelete();
						}}
						beginDelete={beginDelete}
						onBlocked={(id) => {
							settled(id, false);
							finishDelete();
						}}
						focusAfterDelete={focusSetupWorkspaceAction}
					/>
				</div>
			)}
			<div className="field-row saved-workspace-actions">
				{said !== "" && <Said id="savedWorkspaceFailure" kind="failure">{said}</Said>}
				{selected?.available && selected.id !== here && (
					<Button
						size="large"
						variant={primary && !unreadable && !pinUnavailable ? "primary" : "quiet"}
						disabled={disabled || !resumable}
						onClick={() => choose(selected.id)}
					>
						{resumeWorkspace}
					</Button>
				)}
				{!unreadable && (recovery !== "" || pinUnavailable) && (
					<Button disabled={disabled} variant={pinUnavailable ? "primary" : "quiet"} onClick={openSeparate}>
						{separateWorkspace}
					</Button>
				)}
			</div>
		</section>
	);
}
