// Issuing new workspace access under one held control, on a card of its own.
// The control is the row the reader pressed, so the card never asks which. The
// card holds the share under way and the presses on it, which go on after it
// closes. The form (`SessionIssueForm.tsx`) loads as its own part.
import { useState } from "react";
import { accessText as text } from "../../../lib/text/access.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { useCloseForm } from "../behavior/commitment.tsx";
import { SHARE_GROUP } from "../behavior/change_groups.ts";
import { LatePart } from "../controls/Loading.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { closeFinishes, shareGestures } from "../session/access/access_card.ts";
import type { DescribedControl } from "../session/access/held_control.ts";
import { cardAction, type PendingIssue } from "../session/access/share_state.ts";
import { useSessionManagement } from "../session/context.tsx";
import { useAccessPress } from "./access_press.ts";

/** What the card asks, once a reader opens it. */
export const loadIssueForm = kept(() => import("./SessionIssueForm.tsx"));

const SessionIssueForm = arriving(loadIssueForm, (module) => module.SessionIssueForm);

export function SessionIssueModal(
	{ control, open, onClose, onExited }: {
		control: DescribedControl;
		open: boolean;
		onClose(): void;
		onExited?(): void;
	},
) {
	const management = useSessionManagement();
	// Finishing releases the share before the dialog leaves. Keep the receipt
	// visible through the exit instead of drawing a fresh creation form.
	const [finishing, setFinishing] = useState<PendingIssue | null>(null);
	const issue = management.issue ?? finishing;
	const source = issue?.source ?? control;

	// The share from `source` is part of what its view shows.
	const { said: refused, press: ask, clear } = useAccessPress(source, open);

	const gestures = shareGestures(management, source);
	/** Run `press` through the owner. Its refusal is the card's answer. */
	const { busy, run: act } = useAsyncAction(async (_signal, press: () => Promise<void>) => {
		try {
			await ask(press);
		} catch {
			// tolerant: the owner reported the fault, and the card stays usable.
		}
	});
	// Closing lets go of a share as `closeFinishes` says, and the card closes
	// once that press succeeds or stays to say its answer. Otherwise closing
	// takes effect at once.
	const close = () => {
		if (!closeFinishes(issue, busy)) return onClose();
		void act(async () => {
			setFinishing(issue);
			try {
				await gestures.finish();
			} catch (error) {
				setFinishing(null);
				throw error;
			}
			onClose();
		});
	};
	const askedClose = useCloseForm(SHARE_GROUP, close);
	return (
		<Submodal
			title={text.issueTitle}
			titleId="sessionIssueTitle"
			className="session-issue-modal"
			open={open}
			onExited={onExited}
			onClose={askedClose}
		>
			<LatePart what={text.issueTitle}>
				<SessionIssueForm
					control={control}
					source={source}
					issue={issue}
					action={cardAction(issue, source)}
					open={open}
					busy={busy}
					refused={refused}
					gestures={gestures}
					act={act}
					onDiscard={clear}
					onDone={close}
				/>
			</LatePart>
		</Submodal>
	);
}
