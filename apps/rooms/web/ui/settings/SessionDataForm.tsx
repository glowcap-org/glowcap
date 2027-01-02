// The three acts on the session's data, each in its own well. The card around
// them (`SessionData.tsx`) holds what is chosen and what is under way.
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
	sessionDataImportLocalHint,
	sessionDataImportSharedHint,
	sessionDataImportTitle,
	sessionDataIncludeCapabilitiesSaid,
	sessionStateFile,
} from "../../../lib/text/session_settings.ts";
import { sessionDataIncludeCapabilities } from "../../../lib/text/session_places.ts";
import { Button } from "../controls/Button.tsx";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { FilePick } from "../controls/FilePick.tsx";
import { Said } from "../controls/Said.tsx";
import type { SessionDataWork } from "./SessionData.tsx";

export function SessionDataForm({ work, sharedSession, canAdminister }: {
	work: SessionDataWork;
	sharedSession: boolean;
	canAdminister: boolean;
}) {
	const {
		includeCapabilities,
		setIncludeCapabilities,
		file,
		reading,
		exported,
		setExported,
		importError,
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
	} = work;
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
									name={file?.name ?? reading}
									reading={reading !== null}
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
