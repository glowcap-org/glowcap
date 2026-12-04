// The workspaces this browser keeps, asked as one question: which to open.
// Session setup asks it when a tab has none open, and Settings asks it from
// the one that is open, so a workspace reads the same in both. A workspace
// another tab holds stays in the list with the reason it cannot be chosen.
// One no tab holds can be deleted from its row, after a second step, and a
// refused delete says why inside that step, where retrying is.

import { useLayoutEffect, useRef, useState } from "react";
import { Choice, Choices } from "../Choices.tsx";
import { Confirm } from "../Confirm.tsx";
import { IconButton } from "../IconButton.tsx";
import { Said } from "../Said.tsx";
import {
	type savedWorkspaceOptions,
	sessionConfirmKeep,
	workspaceDeleteAsk,
	workspaceDeleteBlocked,
	workspaceDeleteCommit,
	workspaceDeleteSay,
} from "../../../lib/text/session.ts";
import { deleteWorkspace } from "../saved_workspaces.ts";

type Option = ReturnType<typeof savedWorkspaceOptions>[number];

export function WorkspaceChoices(
	{
		labelledBy,
		options,
		selected,
		disabled,
		onSelect,
		onSettled,
		beginDelete,
		onBlocked,
		reportInRow = true,
		focusAfterDelete,
	}: {
		labelledBy: string;
		options: readonly Option[];
		selected: string | undefined;
		disabled: boolean;
		onSelect(id: string): void;
		onSettled(id: string, refusal: string): void;
		beginDelete(): boolean;
		onBlocked?(id: string): void;
		reportInRow?: boolean;
		focusAfterDelete(): void;
	},
) {
	const [asking, setAsking] = useState<string | null>(null);
	const [busy, setBusy] = useState(false);
	const [blocked, setBlocked] = useState(false);
	const [refused, setRefused] = useState("");
	const box = useRef<HTMLDivElement>(null);
	const focused = useRef<string | null>(null);
	const fallback = useRef(focusAfterDelete);
	const focusChoice = () => {
		const answers = box.current?.querySelectorAll<HTMLInputElement>("input[type=radio]:not(:disabled)");
		const answer = answers == null ? undefined : [...answers].find((answer) => answer.checked) ?? answers[0];
		if (answer != null) answer.focus();
		else fallback.current();
	};
	useLayoutEffect(() => {
		fallback.current = focusAfterDelete;
		const id = focused.current;
		if (id == null || options.some((option) => option.id === id)) return;
		focused.current = null;
		if (document.activeElement === document.body) focusChoice();
	});
	useLayoutEffect(() => {
		const list = box.current;
		return () => {
			if (list == null || !list.contains(document.activeElement)) return;
			requestAnimationFrame(() => {
				if (!list.isConnected && document.activeElement === document.body) fallback.current();
			});
		};
	}, []);
	const ask = (id: string | null) => {
		setRefused("");
		setAsking(id);
	};
	const remove = async (id: string) => {
		if (disabled || busy || !beginDelete()) return;
		setBusy(true);
		setRefused("");
		let refusal = "";
		let waited = false;
		try {
			refusal = await deleteWorkspace(id, () => {
				waited = true;
				setBlocked(true);
				onBlocked?.(id);
			});
			if (refusal !== "") {
				if (!waited || reportInRow) setRefused(refusal);
				requestAnimationFrame(() => {
					if (document.activeElement === document.body) {
						const commit = document.getElementById(`commitDeleteWorkspace-${id}`);
						const keep = document.getElementById(`keepWorkspace-${id}`);
						if (commit instanceof HTMLButtonElement && !commit.disabled) commit.focus();
						else if (keep instanceof HTMLButtonElement && !keep.disabled) keep.focus();
						else focusChoice();
					}
				});
				return;
			}
			setAsking(null);
			requestAnimationFrame(() => {
				if (document.activeElement === document.body) focusChoice();
			});
		} finally {
			setBlocked(false);
			setBusy(false);
			onSettled(id, refusal);
		}
	};
	return (
		<div className="workspace-choices" ref={box}>
			<Choices labelledBy={labelledBy}>
				{options.map(({ id, name, said, available, deletable }) => (
					<div
						className="choice-row"
						key={id}
						onFocusCapture={() => focused.current = id}
						onBlurCapture={(event) => {
							const next = event.relatedTarget;
							if (next instanceof Node && !event.currentTarget.contains(next)) focused.current = null;
						}}
					>
						<Choice
							name={labelledBy}
							value={id}
							checked={id === selected}
							disabled={disabled || (busy && !blocked) || !available}
							onChange={() => onSelect(id)}
						>
							<strong>{name}</strong>
							{said}
						</Choice>
						{deletable && asking !== id && (
							<span className="choice-end">
								<IconButton
									id={`deleteWorkspace-${id}`}
									icon="close"
									size="small"
									variant="ghost"
									label={workspaceDeleteAsk(name)}
									disabled={disabled || busy}
									onClick={() => ask(id)}
								/>
							</span>
						)}
						{asking === id && (
							<Confirm
								label={workspaceDeleteAsk(name)}
								say={workspaceDeleteSay}
								keep={sessionConfirmKeep}
								commit={workspaceDeleteCommit}
								commitId={`commitDeleteWorkspace-${id}`}
								keepId={`keepWorkspace-${id}`}
								busy={busy}
								commitDisabled={disabled || !deletable}
								onKeep={() => ask(null)}
								onOpenerGone={focusChoice}
								onCommit={() => void remove(id)}
							/>
						)}
						{asking === id && blocked && reportInRow && <Said kind="warning">{workspaceDeleteBlocked}
						</Said>}
						{asking === id && refused !== "" && <Said kind="failure">{refused}</Said>}
					</div>
				))}
			</Choices>
		</div>
	);
}
