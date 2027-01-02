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
import { EntryAct, EntryActs } from "../controls/EntryAct.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { Icon } from "../controls/icons.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { serverAddressName } from "../../../lib/text/settings.ts";
import {
	reachServerTitle,
	serverAddressRow,
	serverBlockedByBrowser,
	serverChangeLead,
	serverChosenHere,
	serverConnected,
	serverConnecting,
	serverDirectoryUnread,
	serverFactDirectory,
	serverFromPage,
	serverManage,
	serverManageAct,
	serverNoDirectory,
	serverNone,
	serverNoneTitle,
	serverNotConnected,
	settingsCopyDirectory,
	settingsCopyServer,
	settingsRelayAway,
	settingsRelayAwayCheck,
	settingsShareDirectory,
} from "../../../lib/text/settings_panels.ts";
import { saveAndReload } from "../../../lib/text/controls.ts";
import { CopyField } from "../controls/Copy.tsx";
import { useFocusHeir } from "../behavior/focus_heir.ts";
import { serverName } from "../server/server_name.ts";
import { readTrouble, type ServerProbe } from "../server/server_probe.ts";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { readServedDirectory } from "../session/served_directory.ts";
import { PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { relayAway, type RelayReach } from "../state/store.ts";
import { SERVER_ADDRESS_GROUP } from "../behavior/change_groups.ts";
import { useRequestReload } from "../behavior/request_reload.ts";
import { arriving } from "../behavior/lazy.ts";
import { loadServerChoice } from "./loads.ts";
import { ServerDialog } from "./ServerDialog.tsx";
import { ServerTrouble, troubleSaid } from "./ServerTrouble.tsx";

// A page with no server draws the form as part of the tab, which waits for it.
const ServerChoice = arriving(loadServerChoice, (module) => module.ServerChoice);
const ServerRemoval = arriving(loadServerChoice, (module) => module.ServerRemoval);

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
	const store = useRoomsStore();
	const directory = server?.directory ?? null;
	const requestReload = useRequestReload();
	const requestSave = (save: () => void) => requestReload(save, { except: [SERVER_ADDRESS_GROUP] });
	const [managing, setManaging] = useState(false);
	const openModalFrom = useOpenModal();
	const away = relayAway(relay);
	const base = server?.base;
	// While registration is closed, ask the server again: what it last said may
	// be from before.
	const [asked, setAsked] = useState(false);
	useEffect(() => {
		setAsked(false);
		if (!away || base == null) return;
		let current = true;
		void readServedDirectory(store).then(() => {
			if (current) setAsked(true);
		});
		return () => {
			current = false;
		};
	}, [away, base, store]);
	const check = useAsyncAction(() => readServedDirectory(store));
	const fresh = away && !asked ? undefined : server?.read;
	const trouble = readTrouble(fresh);
	const cause = fresh?.kind === "said" ? fresh.said : null;
	// The directory's own line keeps what was last heard while the server is
	// asked again.
	const unread = readTrouble(server?.read) != null;
	const hostsNone = server?.read?.kind === "said" && server.read.said.kind === "elsewhere";
	// The server's own reason is the better one, so the general one is said
	// only when the server is slow to answer.
	const slow = useProgress(away && !asked, PRESENTATION.connection);
	const troubled = away ? asked || slow : directory == null && trouble != null;
	// Trouble that clears takes its buttons along.
	const heir = useFocusHeir<string>((id) => document.getElementById(id));
	const said = relay == null ? null : phase(relay, cause);
	return (
		<>
			<h3 className="well-title overline" id="serverLegend">{reachServerTitle}</h3>
			<div
				className="group well"
				id="serverCard"
				role="group"
				aria-labelledby="serverLegend"
				{...heir.from("serverManage")}
			>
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
							{directory == null && hostsNone
								? <span className="dirfact-why">{serverNoDirectory}</span>
								: directory == null && unread
								? <span className="dirfact-why">{serverDirectoryUnread}</span>
								: (
									<>
										<CopyField
											id={directory == null ? undefined : "directoryLocator"}
											text={directory}
											reading={directory == null && server.read == null}
											label={settingsCopyDirectory}
										/>
										<span className="hint guidance">{settingsShareDirectory}</span>
									</>
								)}
						</dd>
					</dl>
				)}
				{troubled && server != null && (
					<ServerTrouble
						id="serverTrouble"
						base={server.base}
						// A server that answers, or that serves no directory, can still be a
						// relay that turned this browser away, which Rooms retries by itself.
						trouble={trouble == null
							? {
								said: settingsRelayAway(serverName(server.base)),
								next: cause?.kind === "elsewhere" ? settingsRelayAwayCheck : undefined,
							}
							: "why" in trouble
							? { said: trouble.why }
							: troubleSaid(trouble)}
						// Rooms retries the relay by itself, and asking the server again
						// does not hurry it.
						retry={trouble == null ? undefined : { busy: check.busy, run: () => void check.run() }}
					/>
				)}
				{server == null ? <ServerChoice requestSave={requestSave} /> : (
					<EntryActs>
						<EntryAct
							name={serverAddressRow}
							id="serverManage"
							act={serverManageAct}
							onClick={(event) => openModalFrom(event.currentTarget, () => setManaging(true))}
						/>
					</EntryActs>
				)}
			</div>
			{server != null && (
				<ServerDialog
					title={serverManage}
					titleId="serverManageTitle"
					lead={serverChangeLead}
					saveLabel={saveAndReload}
					open={managing}
					onClose={() => setManaging(false)}
					requestSave={requestSave}
				>
					{/* Only a server this browser chose can be removed. The one a page came from is the page's own. */}
					{server.chosen && <ServerRemoval />}
				</ServerDialog>
			)}
		</>
	);
}
