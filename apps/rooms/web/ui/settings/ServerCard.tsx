// The Rooms server this browser uses, shown as facts a person can check: which
// server, whether it answers, what its one address means, and the directory it
// hosts. Every fact is the page's own state, the server in use, the relay's
// reach, and the directory it hosts, so what this card says is what the
// session does.
//
// The card follows the Session card's shape: a mark, the server's name with its
// state as a chip, the facts its one address means, and one line per act. A
// page with no server shows the address field in place, because choosing one
// is the next thing it needs.

import { useEffect, useState } from "react";
import { EntryActs, EntryRow } from "../EntryAct.tsx";
import { TextLine } from "../TextLine.tsx";
import { useAsyncAction } from "../async_action.ts";
import { Icon } from "../icons.tsx";
import { useOpenModal } from "../modal.ts";
import { serverAddressName } from "../../../lib/text/settings.ts";
import {
	reachServerTitle,
	serverBlockedByBrowser,
	serverChange,
	serverChangeAct,
	serverChangeLead,
	serverChosenHere,
	serverConnected,
	serverConnecting,
	serverDirectoryUnread,
	serverFactDirectory,
	serverFromPage,
	serverManageName,
	serverNoDirectory,
	serverNone,
	serverNoneTitle,
	serverNotConnected,
	serverRemoveAct,
	serverRemoveCommit,
	serverRemoveConfirm,
	serverRemoveKeep,
	serverRemoveSaid,
	settingsCopyDirectory,
	settingsCopyServer,
	settingsRelayAway,
	settingsShareDirectory,
} from "../../../lib/text/settings_panels.ts";
import { saveAndReload } from "../../../lib/text/controls.ts";
import { reloadNow } from "../boot.ts";
import { CopyField } from "../Copy.tsx";
import { Said } from "../Said.tsx";
import { refusalText } from "../../../lib/text/failure.ts";
import { chooseServer } from "../server_choice.ts";
import { serverName } from "../server_name.ts";
import { type ProbeOutcome, probeOutcome, type ServerProbe } from "../server_probe.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { Button } from "../Button.tsx";
import { partTryAgain } from "../../../lib/text/page.ts";
import { readServedDirectory } from "../served_directory.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { servedByRooms } from "../page_base.ts";
import { Confirm } from "../Confirm.tsx";
import { relayAway, type RelayReach } from "../store/projection.ts";
import { SERVER_ADDRESS_GROUP } from "./change_groups.ts";
import { useRequestReload } from "./request_reload.ts";
import { arriving, loadServerChoice } from "../chunks.ts";
import { ServerDialog } from "./ServerDialog.tsx";
import { ServerTrouble } from "./ServerTrouble.tsx";

// A page with no server draws the form as part of the tab, which waits for it.
const ServerChoice = arriving(loadServerChoice, (module) => module.ServerChoice);

/** The registration's phase as a chip, with the known browser permission. */
function phase(
	relay: RelayReach,
	cause: ServerProbe | null,
): { tone: "quiet" | "warn" | undefined; said: string } {
	if (relay === "reached") return { tone: undefined, said: serverConnected };
	if (relay === "connecting") return { tone: "quiet", said: serverConnecting };
	if (cause?.kind === "blocked") return { tone: "warn", said: serverBlockedByBrowser };
	return { tone: "warn", said: serverNotConnected };
}

/** The server ended a read without naming its directory. Asking again keeps the
 * button until the directory takes its place. */
function DirectoryUnread() {
	const projection = useRoomsProjection();
	const again = useAsyncAction(() => readServedDirectory(projection));
	return (
		<>
			<span className="dirfact-why">{serverDirectoryUnread}</span>
			<div className="actions">
				<Button variant="quiet" busy={again.busy} onClick={() => void again.run()}>{partTryAgain}</Button>
			</div>
			{again.why !== "" && <Said kind="failure">{again.why}</Said>}
		</>
	);
}

export function ServerCard({ relay }: { relay: RelayReach | null }) {
	// The server is fixed for this page's life: choosing another reloads it.
	const server = useRoomsState((state) => state.server);
	const projection = useRoomsProjection();
	const directory = server?.directory ?? null;
	const requestReload = useRequestReload();
	const requestSave = (save: () => void) => requestReload(save, { except: [SERVER_ADDRESS_GROUP] });
	const [changing, setChanging] = useState(false);
	// Null until removal is asked. Then what the browser refused, empty until it does.
	const [removeRefused, setRemoveRefused] = useState<string | null>(null);
	const openModalFrom = useOpenModal();
	const away = relayAway(relay);
	const base = server?.base;
	// While registration is closed, check what the browser can read. A probe
	// that failed outright says so where the card says the server is away.
	const [probed, setProbed] = useState<ProbeOutcome | null>(null);
	useEffect(() => {
		setProbed(null);
		if (!away || base == null) return;
		let current = true;
		void probeOutcome(base).then((outcome) => {
			if (current) setProbed(outcome);
		});
		return () => {
			current = false;
		};
	}, [away, base]);
	const cause = probed?.kind === "said" ? probed.said : null;
	// The probe's own reason is the better one, so the general one is said
	// only when the probe is slow to answer.
	const slow = useProgress(away && probed == null, PRESENTATION.connection);
	const awaySaid = away && (probed != null || slow);
	// A server that answers, or that serves no directory, can still be a relay
	// that turned this browser away, which Rooms retries by itself.
	const trouble = away && cause != null && cause.kind !== "answers" && cause.kind !== "elsewhere" ? cause : null;
	const check = useAsyncAction(async () => {
		if (base == null) return;
		const outcome = await probeOutcome(base);
		setProbed(outcome);
		if (outcome.kind === "said" && outcome.said.kind === "answers") await readServedDirectory(projection);
	});
	const said = relay == null ? null : phase(relay, cause);
	return (
		<>
			<h3 className="well-title overline" id="serverLegend">{reachServerTitle}</h3>
			<div className="group well" id="serverCard" role="group" aria-labelledby="serverLegend">
				<div className="launch">
					<span className="launch-mark" aria-hidden="true">
						<Icon name="directory" size={18} />
					</span>
					<div className="launch-copy">
						<p className="launch-title">
							{server == null
								? <span id="serverName">{serverNoneTitle}</span>
								: <span className="server-name" id="serverName">{serverName(server.base)}</span>}
							{said != null && server != null && (
								<span className="tag" id="serverConnection" data-tone={said.tone}>{said.said}</span>
							)}
						</p>
						<TextLine guidance>
							{server == null ? serverNone : server.chosen ? serverChosenHere : serverFromPage}
						</TextLine>
					</div>
				</div>
				{server != null && (
					<dl className="dirfacts server-facts">
						{/* The address as another browser's server field takes it. */}
						<dt>{serverAddressName}</dt>
						<dd>
							<CopyField id="serverBase" text={server.base} label={settingsCopyServer} />
						</dd>
						<dt>{serverFactDirectory}</dt>
						<dd>
							{directory == null && server.directoryRead === "answered"
								? <span className="dirfact-why">{serverNoDirectory}</span>
								: directory == null && server.directoryRead === "failed"
								? trouble == null
									? <DirectoryUnread />
									: <span className="dirfact-why">{serverDirectoryUnread}</span>
								: (
									<>
										<CopyField
											id={directory == null ? undefined : "directoryLocator"}
											text={directory}
											label={settingsCopyDirectory}
										/>
										<span className="hint guidance">{settingsShareDirectory}</span>
									</>
								)}
						</dd>
					</dl>
				)}
				{trouble != null && server != null
					? (
						<ServerTrouble
							id="relayAway"
							base={server.base}
							trouble={trouble}
							retry={{ busy: check.busy, run: () => void check.run() }}
						/>
					)
					: awaySaid && server != null && (
						<Said id="relayAway" kind="warning">
							{probed?.kind === "refused" ? probed.why : settingsRelayAway(serverName(server.base))}
						</Said>
					)}
				{server == null ? <ServerChoice requestSave={requestSave} /> : (
					<EntryActs>
						<EntryRow name={serverManageName}>
							<Button
								id="serverChange"
								variant="quiet"
								onClick={(event) => openModalFrom(event.currentTarget, () => setChanging(true))}
							>
								{serverChangeAct}
							</Button>
							{/* Only a server this browser chose can be removed. The one a page came from is the page's own. */}
							{server.chosen && removeRefused == null && (
								<Button
									id="serverRemove"
									variant="quiet"
									onClick={() => setRemoveRefused("")}
								>
									{serverRemoveAct}
								</Button>
							)}
						</EntryRow>
						{server.chosen && removeRefused != null && (
							<li className="entry">
								<Confirm
									label={serverRemoveConfirm}
									say={serverRemoveSaid(servedByRooms())}
									keep={serverRemoveKeep}
									commit={serverRemoveCommit}
									keepId="serverRemoveKeep"
									commitId="serverRemoveCommit"
									onKeep={() => setRemoveRefused(null)}
									onCommit={() =>
										requestReload(() => {
											const refused = chooseServer(null);
											if (refused == null) reloadNow();
											else setRemoveRefused(refusalText(refused));
										})}
								/>
								{removeRefused !== "" && (
									<Said id="serverRemoveRefused" kind="failure">{removeRefused}</Said>
								)}
							</li>
						)}
					</EntryActs>
				)}
			</div>
			{server != null && (
				<ServerDialog
					title={serverChange}
					titleId="serverChangeTitle"
					lead={serverChangeLead}
					saveLabel={saveAndReload}
					open={changing}
					onClose={() => setChanging(false)}
					requestSave={requestSave}
				/>
			)}
		</>
	);
}
