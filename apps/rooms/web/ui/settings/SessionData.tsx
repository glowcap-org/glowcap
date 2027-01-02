// The session's data, on a card of its own: a copy out, a copy in, and
// starting over. Three acts with three different weights, so each has a well
// and a title, and the one that cannot be undone asks first.
//
// Rooms and settings are what this card is about. Messages are kept
// separately, under Message history on the tab this card opens from, and the
// lead says so once so nobody exports a file expecting their history in it.

import { useCallback, useEffect, useRef, useState } from "react";
import { useAnswer } from "../behavior/answer.ts";
import { saveAs } from "../content/download.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import {
	sessionDataClearLocalCommit,
	sessionDataClearLocalDone,
	sessionDataClearSharedCommit,
	sessionDataClearSharedDone,
	sessionDataExport,
	sessionDataImport,
	sessionDataImported,
	sessionDataLocalLead,
	sessionDataLocalTitle,
	sessionDataMessagesApart,
	sessionDataSharedAdminLead,
	sessionDataSharedLead,
	sessionDataSharedTitle,
	sessionStateSaved,
} from "../../../lib/text/session_settings.ts";
import { useSessionActs } from "../session/acts.ts";
import { Submodal } from "../controls/Submodal.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useChangeGroup, useCommitments, useConfirmedAct } from "../behavior/commitment.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart } from "../controls/Loading.tsx";

const STATE_FILE = "glowcap-rooms-state.json";

const loadDataForm = kept(() => import("./SessionDataForm.tsx"));

const SessionDataForm = arriving(loadDataForm, (module) => module.SessionDataForm);

/** What the card has chosen and has under way. It outlasts the form, so an
 * import, an export or a clear goes on once the card has closed. */
function useSessionData({ open, onClose, sharedSession }: { open: boolean; onClose(): void; sharedSession: boolean }) {
	const acts = useSessionActs();
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const [includeCapabilities, setIncludeCapabilities] = useState(false);
	const [chosen, setChosen] = useState<File | null>(null);
	const readFile = useCallback(async () => {
		if (chosen === null) return null;
		return { name: chosen.name, text: await chosen.text() };
	}, [chosen]);
	const read = useAnswer(open && chosen != null ? readFile : null);
	const file = read.value ?? null;
	const [exported, setExported] = useState("");
	const [imported, setImported] = useState("");
	const [cleared, setCleared] = useState("");
	const [confirming, setConfirming] = useState(false);
	// One data operation at a time: an export taken during an import or a
	// clear would save a state that is in the middle of changing.
	const running = useRef(false);
	const alone = async (work: () => Promise<string>): Promise<string> => {
		if (running.current) return "";
		running.current = true;
		try {
			return await work();
		} finally {
			running.current = false;
		}
	};
	const clearCommit = sharedSession ? sessionDataClearSharedCommit : sessionDataClearLocalCommit;
	const exporting = useAsyncAction(
		() =>
			alone(async () => {
				setExported("");
				const blob = new Blob([await acts.exportRoomsState(includeCapabilities)], {
					type: "application/json",
				});
				const url = URL.createObjectURL(blob);
				saveAs(url, STATE_FILE);
				URL.revokeObjectURL(url);
				setExported(sessionStateSaved(STATE_FILE));
				return "";
			}),
		useLateRefusal((why) => pressRefused(sessionDataExport, why)),
		open,
	);
	const { save: importing, settling } = useFormSave(
		(chosen: { name: string; text: string }) =>
			alone(async () => {
				setImported("");
				const why = await acts.importRoomsState(chosen.text);
				if (why === "") {
					setChosen(null);
					setImported(sessionDataImported(chosen.name));
				}
				return why;
			}),
		(why) => pressRefused(sessionDataImport, why),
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
	const busy = exporting.busy || importing.busy || clearing.busy;
	// The card stays mounted closed, and opens without what it refused before.
	useEffect(() => {
		if (!open) return;
		exporting.clear();
		clearing.clear();
	}, [open, exporting, clearing]);
	useChangeGroup("settings-session-data", {
		dirty: file !== null,
		discard: () => {
			setChosen(null);
			importing.clear();
			setConfirming(false);
		},
		settling,
	});
	const close = () => {
		setChosen(null);
		onClose();
	};
	const choose = (next: File | null) => {
		importing.clear();
		setImported("");
		setChosen(next);
	};
	return {
		includeCapabilities,
		setIncludeCapabilities,
		file,
		reading: read.reading ? chosen?.name ?? null : null,
		exported,
		setExported,
		importError: read.refused ?? "",
		imported,
		cleared,
		setCleared,
		confirming,
		setConfirming,
		commitments,
		confirmed,
		clearCommit,
		exporting,
		importing,
		clearing,
		busy,
		choose,
		close,
	};
}

/** What the form draws and presses. */
export type SessionDataWork = Omit<ReturnType<typeof useSessionData>, "close">;

export function SessionDataModal(
	{ open, onClose, sharedSession, canAdminister }: {
		open: boolean;
		onClose(): void;
		sharedSession: boolean;
		canAdminister: boolean;
	},
) {
	const { close, ...work } = useSessionData({ open, onClose, sharedSession });
	const dataLabel = sharedSession ? sessionDataSharedTitle : sessionDataLocalTitle;
	return (
		<Submodal
			title={dataLabel}
			titleId="sessionDataTitle"
			className="session-data-modal"
			open={open}
			onClose={() => work.commitments.request(close, { only: ["settings-session-data"] })}
		>
			<p className="lead guidance">
				{sharedSession
					? canAdminister ? sessionDataSharedAdminLead : sessionDataSharedLead
					: sessionDataLocalLead} {sessionDataMessagesApart}
			</p>
			<LatePart what={dataLabel}>
				<SessionDataForm work={work} sharedSession={sharedSession} canAdminister={canAdminister} />
			</LatePart>
		</Submodal>
	);
}
