// Choices belong to the open dialog. SessionData keeps the shared busy flag
// for work that can continue after the dialog closes.
import { useFormSave } from "../behavior/form_save.ts";
import { saveAs } from "../content/download.ts";
import { useAnswer } from "../behavior/answer.ts";
import { sessionConfirmKeep } from "../../../lib/text/session.ts";
import {
	sessionDataClearLocalAsk,
	sessionDataClearLocalHint,
	sessionDataClearLocalLabel,
	sessionDataClearLocalSay,
	sessionDataClearLocalTitle,
	sessionDataClearSharedAsk,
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
	sessionStateFile,
	sessionStateSaved,
} from "../../../lib/text/session_settings.ts";
import { sessionDataIncludeCapabilities } from "../../../lib/text/session_places.ts";
import { Button } from "../controls/Button.tsx";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { FilePick } from "../controls/FilePick.tsx";
import { Said } from "../controls/Said.tsx";
import { useCallback, useEffect, useState } from "react";
import { useSessionActs } from "../session/acts.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { useChangeGroup, useConfirmedAct } from "../behavior/commitment.tsx";
import type { SessionDataWork } from "./SessionData.tsx";

const STATE_FILE = "glowcap-rooms-state.json";

export function SessionDataForm({ work, sharedSession, canAdminister, open }: {
	open: boolean;
	work: SessionDataWork;
	sharedSession: boolean;
	canAdminister: boolean;
}) {
	const {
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
	} = work;
	const acts = useSessionActs();
	const confirmed = useConfirmedAct();
	const [includeCapabilities, setIncludeCapabilities] = useState(false);
	const [chosen, setChosen] = useState<File | null>(null);
	const readFile = useCallback(async () => {
		if (chosen === null) return null;
		return { name: chosen.name, text: await chosen.text() };
	}, [chosen]);
	const read = useAnswer(open && canAdminister && chosen != null ? readFile : null);
	const file = read.value ?? null;

	const [imported, setImported] = useState("");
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
	const busy = exporting.busy || importing.busy || clearing.busy;
	// An opt-in to export capabilities belongs to one visit with access.
	useEffect(() => {
		if (open && canAdminister) return;
		setIncludeCapabilities(false);
		setConfirming(false);
		setChosen(null);
	}, [open, canAdminister, setConfirming]);
	useChangeGroup("settings-session-data", {
		dirty: file !== null,
		discard: () => {
			setChosen(null);
			importing.clear();
			setConfirming(false);
		},
		settling,
	});
	const choose = (next: File | null) => {
		importing.clear();
		setImported("");
		setChosen(next);
	};
	const download = async () => {
		const blob = new Blob([await acts.exportRoomsState(canAdminister && includeCapabilities)], {
			type: "application/json",
		});
		const url = URL.createObjectURL(blob);
		try {
			saveAs(url, STATE_FILE);
		} finally {
			URL.revokeObjectURL(url);
		}
		return sessionStateSaved(STATE_FILE);
	};
	return (
		<>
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
							disabled={busy}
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
						onClick={() => void exporting.run(download)}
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
							said={read.refused || importing.why}
						>
							{(wiring) => (
								<FilePick
									id={wiring.id}
									accept="application/json,.json"
									describedBy={wiring.describedBy}
									invalid={wiring.invalid}
									disabled={busy}
									name={file?.name ?? (read.reading ? chosen?.name ?? null : null)}
									reading={read.reading}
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
		</>
	);
}
