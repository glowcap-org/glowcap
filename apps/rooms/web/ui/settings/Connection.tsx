// The Connection tab of Settings: the Rooms server, the home directory, and
// how direct messages connect. The dialog owns what must outlive the panel:
// the unsaved choice, and the acts a tab change must not drop.

import {
	dmConnectionTitle,
	reachAboutDirectory,
	settingsDmDefault,
	settingsDmDirectLabel,
	settingsDmDirectSaid,
	settingsDmEncrypted,
	settingsDmFastestLabel,
	settingsDmFastestSaid,
	settingsDmNoServer,
	settingsDmRelayLabel,
	settingsDmRelayNeedsServer,
	settingsDmRelaySaid,
	settingsDmReload,
	settingsDmUseFastest,
	settingsHomeAbout,
	settingsHomeAway,
	settingsHomeChoice,
	settingsHomeHint,
	settingsHomeHintEmpty,
	settingsHomeLabel,
	settingsHomeNone,
	settingsHomeOption,
	settingsHomeServerName,
	settingsHomeUseServer,
} from "../../../lib/text/settings_panels.ts";
import { saveAndReload } from "../../../lib/text/controls.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { type RoomsSessionController, useRoomsSession } from "../controller/session.ts";
import type { DmMode } from "../dm_transport.ts";
import { Button } from "../Button.tsx";
import { Choice, Choices } from "../Choices.tsx";
import { useCommitments } from "../commitment.tsx";
import { dirId, type DirView } from "../directory.ts";
import { EntryAct, EntryActs } from "../EntryAct.tsx";
import { Field } from "../Field.tsx";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { Said } from "../Said.tsx";
import { Select } from "../Select.tsx";
import { directoryName } from "../text.ts";
import { ServerCard } from "./ServerCard.tsx";

/** Which press is choosing home: the select, or the server's own directory. */
export type HomeChoosing = "select" | "served";

/** The radios, in the order they are drawn, the default first. */
const DM_CHOICES: readonly { value: DmMode; label: string; said: string }[] = [
	{ value: "fastest", label: settingsDmFastestLabel, said: settingsDmFastestSaid },
	{ value: "webrtc", label: settingsDmDirectLabel, said: settingsDmDirectSaid },
	{ value: "relay", label: settingsDmRelayLabel, said: settingsDmRelaySaid },
];

interface ConnectionSettingsProps {
	/** The directory this page came from, while this tab still holds it. */
	dir: DirView | null;
	/** The home choice the dialog runs, with which press asked for it. */
	home: {
		why: string;
		busy: HomeChoosing | null;
		choose(id: Parameters<RoomsSessionController["chooseHomeDirectory"]>[0], from: HomeChoosing): void;
	};
	/** The direct message choice the dialog holds until it is saved. */
	dm: {
		chosen: DmMode;
		saved: DmMode;
		dirty: boolean;
		busy: boolean;
		why: string;
		choose(next: DmMode): void;
		request(next: DmMode): void;
	};
}

export function ConnectionSettings({ dir, home, dm }: ConnectionSettingsProps) {
	const dirs = useRoomsState((state) => state.dirs);
	const session = useRoomsSession();
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const canInteract = useSessionPermission("interactWorkspace");
	const relay = useRoomsState((state) => state.relay);
	const hasServer = useRoomsState((state) => state.server != null);
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const homeAway = homeDirectory !== null && dirs.get(homeDirectory)?.session === "disconnected";
	// The directory this page's server hosts, offered as home when the session
	// holds it and home is somewhere else: after a server restart, the one
	// press that moves home to the directory that answers.
	const roomLoc = useRoomsState((state) => state.server?.directory ?? null);
	const served = roomLoc == null ? null : session.directoryId(roomLoc);
	const servedHome = served !== null && served !== homeDirectory && dirs.has(served) ? served : null;
	return (
		<>
			<ServerCard relay={relay} />
			{canInteract && (
				<>
					<h3 className="well-title overline" id="homeLegend">{settingsHomeLabel}</h3>
					<div className="group well" role="group" aria-labelledby="homeLegend">
						<Field
							id="homeDirectory"
							label={settingsHomeChoice}
							hint={dirs.size === 0 ? settingsHomeHintEmpty : settingsHomeHint}
							said={home.why}
						>
							{(wiring) => (
								<span className="select-wrap">
									<Select
										id={wiring.id}
										aria-describedby={wiring.describedBy}
										aria-invalid={wiring.invalid}
										value={homeDirectory ?? ""}
										// A home being chosen keeps the keyboard and
										// refuses another choice until it lands.
										aria-disabled={home.busy === "select" || undefined}
										disabled={home.busy === "served" ||
											(home.busy == null && dirs.size === 0)}
										onChange={(event) => {
											const chosen = event.target.value;
											home.choose(chosen === "" ? null : dirId(chosen), "select");
										}}
									>
										<option value="">{settingsHomeNone}</option>
										{[...dirs.values()].map((held) => (
											<option key={held.id} value={held.id}>
												{settingsHomeOption(
													directoryName(held.id, null),
													held.session === "disconnected",
												)}
											</option>
										))}
									</Select>
								</span>
							)}
						</Field>
						{homeAway && <Said id="homeAway" kind="warning">{settingsHomeAway}</Said>}
						{(dir !== null || servedHome !== null) && (
							<EntryActs>
								{servedHome !== null && (
									<EntryAct
										name={settingsHomeServerName}
										id="settingsServerHome"
										act={settingsHomeUseServer}
										// The fix for a home that does not answer leads; otherwise
										// it is one choice among the others.
										variant={homeAway || homeDirectory === null ? "primary" : "quiet"}
										busy={home.busy === "served"}
										disabled={home.busy === "select"}
										onClick={() => home.choose(servedHome, "served")}
									/>
								)}
								{dir !== null && (
									<EntryAct
										name={settingsHomeAbout}
										id="settingsAboutDir"
										act={reachAboutDirectory}
										onClick={() =>
											commitments.request(() => browser.showDirectory(dir.id), {
												leaving: "everything",
											})}
									/>
								)}
							</EntryActs>
						)}
					</div>
				</>
			)}
			{canInteract && (
				<>
					<h3 className="well-title overline" id="dmLegend">{dmConnectionTitle}</h3>
					{hasServer
						? (
							<form
								id="dmSettingsForm"
								className="group well"
								role="group"
								aria-labelledby="dmLegend"
								onSubmit={(event) => {
									event.preventDefault();
									dm.request(dm.chosen);
								}}
							>
								<Choices labelledBy="dmLegend">
									{DM_CHOICES.map((choice) => (
										<Choice
											key={choice.value}
											name="dm"
											value={choice.value}
											checked={dm.chosen === choice.value}
											busy={dm.busy}
											onChange={() => dm.choose(choice.value)}
										>
											<strong>
												{choice.label}
												{choice.value === "fastest" && (
													<>
														{" "}
														<span className="tag" data-tone="quiet">
															{settingsDmDefault}
														</span>
													</>
												)}
											</strong>
											{choice.said}
										</Choice>
									))}
								</Choices>
								<p className="hint guidance" id="dmReloadHint">
									{settingsDmEncrypted} {settingsDmReload}
								</p>
								{dm.why !== "" && <Said kind="failure">{dm.why}</Said>}
								<div className="actions">
									<Button
										id="dmSave"
										type="submit"
										busy={dm.busy}
										disabled={!dm.dirty}
									>
										{saveAndReload}
									</Button>
								</div>
							</form>
						)
						: (
							// With no Rooms server the page has one route to offer, so this
							// says what it is and what a server adds. A saved choice of the
							// server's relay is kept as it is, with one way back.
							<div className="group well" role="group" aria-labelledby="dmLegend">
								{dm.saved === "relay"
									? (
										<>
											<Said id="dmNeedsServer" kind="warning">
												{settingsDmRelayNeedsServer}
											</Said>
											{dm.why !== "" && <Said kind="failure">{dm.why}</Said>}
											<p className="hint guidance" id="dmUseFastestHint">
												{settingsDmReload}
											</p>
											<div className="actions">
												<Button
													id="dmUseFastest"
													busy={dm.busy}
													onClick={() => dm.request("fastest")}
												>
													{settingsDmUseFastest}
												</Button>
											</div>
										</>
									)
									: (
										<p className="hint guidance" id="dmNoServer">
											{settingsDmNoServer}
										</p>
									)}
							</div>
						)}
				</>
			)}
		</>
	);
}
