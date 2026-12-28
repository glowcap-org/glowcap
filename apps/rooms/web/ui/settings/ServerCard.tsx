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
import { EntryAct, EntryActs } from "../EntryAct.tsx";
import { TextLine } from "../TextLine.tsx";
import { Icon } from "../icons.tsx";
import { useOpenModal } from "../modal.ts";
import { serverAddressName, serverReplyTimedOut, serverReplyUnavailable } from "../../../lib/text/settings.ts";
import {
	reachServerTitle,
	serverAwayBlocked,
	serverBlockedByBrowser,
	serverChange,
	serverChangeAct,
	serverChangeLead,
	serverChangeName,
	serverChosenHere,
	serverConnected,
	serverConnecting,
	serverFactDirectory,
	serverFromPage,
	serverNoDirectory,
	serverNone,
	serverNoneTitle,
	serverNotConnected,
	serverRemoveAct,
	serverRemoveCommit,
	serverRemoveConfirm,
	serverRemoveKeep,
	serverRemoveName,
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
import { chooseServer, serverName } from "../server_choice.ts";
import { probeOutcome, type ServerProbe } from "../server_probe.ts";
import { useRoomsState } from "../hooks.ts";
import { servedByRooms } from "../page_base.ts";
import { Confirm } from "../Confirm.tsx";
import { relayAway, type RelayReach } from "../store/projection.ts";
import { SERVER_ADDRESS_GROUP } from "./change_groups.ts";
import { useRequestReload } from "./request_reload.ts";
import { ServerChoice } from "./ServerChoice.tsx";
import { ServerDialog } from "./ServerDialog.tsx";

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

export function ServerCard({ relay }: { relay: RelayReach | null }) {
	// The server is fixed for this page's life: choosing another reloads it.
	const server = useRoomsState((state) => state.server);
	const directory = server?.directory ?? null;
	const requestReload = useRequestReload();
	const requestSave = (save: () => void) => requestReload(save, { except: [SERVER_ADDRESS_GROUP] });
	const [changing, setChanging] = useState(false);
	// Null until removal is asked. Then what the browser refused, empty until it does.
	const [removeRefused, setRemoveRefused] = useState<string | null>(null);
	const openModalFrom = useOpenModal();
	const away = relayAway(relay);
	// While registration is closed, check what the browser can read.
	const [cause, setCause] = useState<ServerProbe | null>(null);
	// A probe that failed outright says so where the card says the server is away.
	const [probeRefused, setProbeRefused] = useState("");
	useEffect(() => {
		setProbeRefused("");
		if (!away || server == null) {
			setCause(null);
			return;
		}
		let current = true;
		void probeOutcome(server.base).then((outcome) => {
			if (!current) return;
			if (outcome.kind === "said") setCause(outcome.said);
			else {
				setCause(null);
				setProbeRefused(outcome.why);
			}
		});
		return () => {
			current = false;
		};
	}, [away, server]);
	const said = relay == null ? null : phase(relay, cause);
	// A directory the page could not read is unknown, not absent, while the
	// server is away, so its row waits for a server that answers.
	const directoryKnown = directory != null || !away;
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
						{directoryKnown && (
							<>
								<dt>{serverFactDirectory}</dt>
								<dd>
									{directory == null ? <span className="dirfact-why">{serverNoDirectory}</span> : (
										<>
											<CopyField
												id="directoryLocator"
												text={directory}
												label={settingsCopyDirectory}
											/>
											<span className="hint guidance">{settingsShareDirectory}</span>
										</>
									)}
								</dd>
							</>
						)}
					</dl>
				)}
				{away && server != null && (
					<Said id="relayAway" kind="warning">
						{probeRefused !== ""
							? probeRefused
							: cause?.kind === "unavailable"
							? serverReplyUnavailable(location.origin)
							: cause?.kind === "blocked"
							? serverAwayBlocked(cause.permission)
							: cause?.kind === "timedOut"
							? serverReplyTimedOut
							: settingsRelayAway(serverName(server.base))}
					</Said>
				)}
				{server == null ? <ServerChoice requestSave={requestSave} /> : (
					<EntryActs>
						<EntryAct
							name={serverChangeName}
							id="serverChange"
							act={serverChangeAct}
							onClick={(event) => openModalFrom(event.currentTarget, () => setChanging(true))}
						/>
						{/* Only a server this browser chose can be removed. The one a page came from is the page's own. */}
						{server.chosen && (removeRefused != null
							? (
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
							)
							: (
								<EntryAct
									name={serverRemoveName}
									id="serverRemove"
									act={serverRemoveAct}
									onClick={() => setRemoveRefused("")}
								/>
							))}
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
