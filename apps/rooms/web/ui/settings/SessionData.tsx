// The session's data, on a card of its own: a copy out, a copy in, and
// starting over. Three acts with three different weights, so each has a well
// and a title, and the one that cannot be undone asks first.
//
// Rooms and settings are what this card is about. Messages are kept
// separately, under Message history on the tab this card opens from, and the
// lead says so once so nobody exports a file expecting their history in it.

import { useEffect, useRef, useState } from "react";
import { refusalText } from "../../../lib/text/failure.ts";
import { saveAs } from "../content/download.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import {
	sessionDataClearLocalAsk,
	sessionDataClearLocalCommit,
	sessionDataClearLocalDone,
	sessionDataClearLocalHint,
	sessionDataClearLocalLabel,
	sessionDataClearLocalSay,
	sessionDataClearLocalTitle,
	sessionDataClearSharedAsk,
	sessionDataClearSharedCommit,
	sessionDataClearSharedDone,
	sessionDataClearSharedHint,
	sessionDataClearSharedLabel,
	sessionDataClearSharedSay,
	sessionDataClearSharedTitle,
	sessionDataExport,
	sessionDataExportTitle,
	sessionDataImport,
	sessionDataImported,
	sessionDataImportLocalHint,
	sessionDataImportSharedHint,
	sessionDataImportTitle,
	sessionDataIncludeCapabilitiesSaid,
	sessionDataLocalLead,
	sessionDataLocalTitle,
	sessionDataMessagesApart,
	sessionDataSharedAdminLead,
	sessionDataSharedLead,
	sessionDataSharedTitle,
	sessionStateFile,
	sessionStateSaved,
} from "../../../lib/text/session_settings.ts";
import { sessionDataIncludeCapabilities } from "../../../lib/text/session_places.ts";
import { Button } from "../controls/Button.tsx";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { FilePick } from "../controls/FilePick.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Said } from "../controls/Said.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useChangeGroup, useCommitments, useConfirmedAct } from "../behavior/commitment.tsx";
import { useFormSave } from "../behavior/form_save.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";

const STATE_FILE = "glowcap-rooms-state.json";

export function SessionDataModal(
	{ open, onClose, sharedSession, canAdminister }: {
		open: boolean;
		onClose(): void;
		sharedSession: boolean;
		canAdminister: boolean;
	},
) {
	const session = useRoomsSession();
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const [includeCapabilities, setIncludeCapabilities] = useState(false);
	const [file, setFile] = useState<{ name: string; text: string } | null>(null);
	const [exported, setExported] = useState("");
	const [importError, setImportError] = useState("");
	const [imported, setImported] = useState("");
	const [cleared, setCleared] = useState("");
	const [confirming, setConfirming] = useState(false);
	const selection = useRef(0);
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
				const blob = new Blob([await session.exportRoomsState(includeCapabilities)], {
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
				setImportError("");
				setImported("");
				const why = await session.importRoomsState(chosen.text);
				if (why === "") {
					selection.current += 1;
					setFile(null);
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
				const why = await session.clearRoomsState();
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
	const dataLabel = sharedSession ? sessionDataSharedTitle : sessionDataLocalTitle;
	useChangeGroup("settings-session-data", {
		dirty: file !== null,
		discard: () => {
			selection.current += 1;
			setFile(null);
			setImportError("");
			importing.clear();
			setConfirming(false);
		},
		settling,
	});
	const close = () => {
		selection.current += 1;
		onClose();
	};

	const choose = (chosen: File | null) => {
		const generation = ++selection.current;
		setImportError("");
		importing.clear();
		setImported("");
		setFile(null);
		if (chosen === null) {
			return;
		}
		void chosen.text().then(
			(text) => {
				if (selection.current === generation) setFile({ name: chosen.name, text });
			},
			(cause) => {
				if (selection.current === generation) {
					setImportError(refusalText(cause));
				}
			},
		);
	};
	return (
		<Submodal
			title={dataLabel}
			titleId="sessionDataTitle"
			className="session-data-modal"
			open={open}
			onClose={() => commitments.request(close, { only: ["settings-session-data"] })}
		>
			<p className="lead guidance">
				{sharedSession
					? canAdminister ? sessionDataSharedAdminLead : sessionDataSharedLead
					: sessionDataLocalLead} {sessionDataMessagesApart}
			</p>
			<h3 className="well-title overline" id="stateExportLegend">{sessionDataExportTitle}</h3>
			<div
				className="group well"
				role="group"
				aria-labelledby="stateExportLegend"
			>
				{canAdminister && (
					<label className="check-row">
						<Checkbox
							id="stateIncludeCapabilities"
							checked={includeCapabilities}
							onChange={(event) => {
								setIncludeCapabilities(event.currentTarget.checked);
								setExported("");
							}}
						/>
						<span>
							<strong>{sessionDataIncludeCapabilities}</strong>
							{sessionDataIncludeCapabilitiesSaid(sharedSession)}
						</span>
					</label>
				)}
				<div className="actions">
					<Button
						id="stateDownload"
						type="button"
						busy={exporting.busy}
						disabled={busy}
						onClick={() => void exporting.run()}
					>
						{sessionDataExport}
					</Button>
				</div>
				{exported !== "" && <Said id="stateExported" kind="success">{exported}</Said>}
				{exporting.why !== "" && <Said kind="failure">{exporting.why}</Said>}
			</div>
			{canAdminister && (
				<>
					<h3 className="well-title overline" id="stateImportLegend">{sessionDataImportTitle}</h3>
					<form
						className="group well"
						role="group"
						aria-labelledby="stateImportLegend"
						onSubmit={(event) => {
							event.preventDefault();
							if (file !== null) {
								commitments.request(() => importing.run(file), { except: ["settings-session-data"] });
							}
						}}
					>
						<Field
							id="stateImport"
							label={sessionStateFile}
							hint={sharedSession ? sessionDataImportSharedHint : sessionDataImportLocalHint}
							said={importError || importing.why}
						>
							{(wiring) => (
								<FilePick
									id={wiring.id}
									accept="application/json,.json"
									describedBy={wiring.describedBy}
									invalid={wiring.invalid}
									disabled={busy}
									name={file?.name ?? null}
									onChoose={choose}
								/>
							)}
						</Field>
						<div className="actions">
							<Button
								id="stateImportGo"
								type="submit"
								busy={importing.busy}
								disabled={file === null || busy}
							>
								{sessionDataImport}
							</Button>
						</div>
						{imported !== "" && <Said id="stateImported" kind="success">{imported}</Said>}
					</form>
					<h3 className="well-title overline" id="stateClearLegend">
						{sharedSession ? sessionDataClearSharedTitle : sessionDataClearLocalTitle}
					</h3>
					<div
						className="group well"
						role="group"
						aria-labelledby="stateClearLegend"
					>
						<p className="hint guidance">
							{sharedSession ? sessionDataClearSharedHint : sessionDataClearLocalHint}
						</p>
						{confirming
							? (
								<Confirm
									label={sharedSession ? sessionDataClearSharedLabel : sessionDataClearLocalLabel}
									say={sharedSession ? sessionDataClearSharedSay : sessionDataClearLocalSay}
									keep={sessionConfirmKeep}
									commit={clearCommit}
									busy={clearing.busy}
									commitDisabled={busy && !clearing.busy}
									keepId="stateClearKeep"
									commitId="stateClear"
									waiting={confirmed.waiting}
									onKeep={() => {
										confirmed.withdraw();
										clearing.clear();
										setConfirming(false);
									}}
									onCommit={() => commitments.request(() => clearing.run(), { act: confirmed.act })}
								/>
							)
							: (
								<div className="actions">
									<Button
										id="stateClearAsk"
										type="button"
										variant="quiet"
										disabled={busy}
										onClick={() => {
											setCleared("");
											clearing.clear();
											setConfirming(true);
										}}
									>
										{sharedSession ? sessionDataClearSharedAsk : sessionDataClearLocalAsk}
									</Button>
								</div>
							)}
						{cleared !== "" && <Said kind="success">{cleared}</Said>}
						{clearing.why !== "" && <Said kind="failure">{clearing.why}</Said>}
					</div>
				</>
			)}
		</Submodal>
	);
}
