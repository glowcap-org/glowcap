// The session's data, on a card of its own: a copy out, a copy in, and
// starting over. Three acts with three different weights, so each has a well
// and a title, and the one that cannot be undone asks first.
//
// Rooms and settings are what this card is about. Messages are kept
// separately, under Message history on the tab this card opens from, and the
// lead says so once so nobody exports a file expecting their history in it.

import { useEffect, useRef, useState } from "react";
import { pressRefused } from "../../../lib/text/controls.ts";
import {
	sessionDataClearLocalCommit,
	sessionDataClearLocalDone,
	sessionDataClearSharedCommit,
	sessionDataClearSharedDone,
	sessionDataExport,
	sessionDataLocalLead,
	sessionDataLocalTitle,
	sessionDataMessagesApart,
	sessionDataSharedAdminLead,
	sessionDataSharedLead,
	sessionDataSharedTitle,
} from "../../../lib/text/session_settings.ts";
import { useSessionActs } from "../session/acts.ts";
import { Submodal } from "../controls/Submodal.tsx";
import { useAsyncAction, withCleanup } from "../behavior/async_action.ts";
import { useCommitments } from "../behavior/commitment.tsx";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart } from "../controls/Loading.tsx";

const loadDataForm = kept(() => import("./SessionDataForm.tsx"));

const SessionDataForm = arriving(loadDataForm, (module) => module.SessionDataForm);

/** Export and clear can outlast the form. Keep those presses and the
 * exclusion between operations here. File contents and consent belong to
 * the opened form alone. */
function useSessionData(open: boolean, sharedSession: boolean) {
	const acts = useSessionActs();
	const commitments = useCommitments();
	const [exported, setExported] = useState("");
	const [cleared, setCleared] = useState("");
	const [confirming, setConfirming] = useState(false);
	// One data operation at a time: an export taken during an import or a
	// clear would save a state that is in the middle of changing.
	const running = useRef(false);
	const alone = async (work: () => Promise<string>): Promise<string> => {
		if (running.current) return "";
		running.current = true;
		return await withCleanup(work, () => {
			running.current = false;
		});
	};
	const clearCommit = sharedSession ? sessionDataClearSharedCommit : sessionDataClearLocalCommit;
	const exporting = useAsyncAction(
		(_signal, download: () => Promise<string>) =>
			alone(async () => {
				setExported("");
				setExported(await download());
				return "";
			}),
		useLateRefusal((why) => pressRefused(sessionDataExport, why)),
		open,
	);
	const clearing = useAsyncAction(
		() =>
			alone(async () => {
				setCleared("");
				const why = await acts.clearRoomsState();
				// The browser stays on the emptied session, so the pane says it went
				// through and folds the question, or the row reads as still waiting.
				if (why === "") {
					setConfirming(false);
					setCleared(sharedSession ? sessionDataClearSharedDone : sessionDataClearLocalDone);
				}
				return why;
			}),
		useLateRefusal((why) => pressRefused(clearCommit, why)),
		open,
	);
	const { clear: clearExport } = exporting;
	const { clear: clearRemoval } = clearing;
	// The card stays mounted closed, and opens without what it refused before.
	useEffect(() => {
		if (!open) return;
		clearExport();
		clearRemoval();
	}, [open, clearExport, clearRemoval]);
	return {
		alone,
		exporting,
		exported,
		setExported,
		cleared,
		setCleared,
		confirming,
		setConfirming,
		commitments,
		clearCommit,
		clearing,
	};
}
export type SessionDataWork = ReturnType<typeof useSessionData>;

export function SessionDataModal(
	{ open, onClose, sharedSession, canAdminister }: {
		open: boolean;
		onClose(): void;
		sharedSession: boolean;
		canAdminister: boolean;
	},
) {
	const work = useSessionData(open, sharedSession);
	const dataLabel = sharedSession ? sessionDataSharedTitle : sessionDataLocalTitle;
	return (
		<Submodal
			title={dataLabel}
			titleId="sessionDataTitle"
			className="session-data-modal"
			open={open}
			onClose={() => work.commitments.request(onClose, { only: ["settings-session-data"] })}
		>
			<p className="lead guidance">
				{sharedSession
					? canAdminister ? sessionDataSharedAdminLead : sessionDataSharedLead
					: sessionDataLocalLead} {sessionDataMessagesApart}
			</p>
			<LatePart what={dataLabel}>
				<SessionDataForm open={open} work={work} sharedSession={sharedSession} canAdminister={canAdminister} />
			</LatePart>
		</Submodal>
	);
}
