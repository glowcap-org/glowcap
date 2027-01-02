// The Session tab: who keeps this workspace, whether messages are retained, and
// the explicit moves that replace or export that data owner.
//
// Independently held session management remains available to local owners and
// observers. Room authority and operations live under Holdings.
//
// Attaching a session and replacing stored state open cards of their own. A
// bearer link needs a line to itself and a sentence about what it hands over.
// Operations needing a decision are promoted by the persistent notice, which
// Settings covers, and retained receipts the notice does not count stay
// reachable here, so the unfinished-changes list is offered while it has rows.

import { useState } from "react";
import { useOpenSession } from "../state/app_acts.ts";
import { Button } from "../controls/Button.tsx";
import { EntryAct, EntryActs } from "../controls/EntryAct.tsx";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { Icon } from "../controls/icons.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { HistorySettings } from "./History.tsx";
import { SessionDataModal } from "./SessionData.tsx";
import { SessionMoves } from "./SessionMoves.tsx";
import { SessionAccessModal } from "./SessionAccess.tsx";
import { SessionRecoveryModal } from "./recovery/SessionRecovery.tsx";
import { useSession, useSessionManagement } from "../session/context.tsx";
import { useProgress } from "../behavior/presentation.ts";
import { useOpenChanges } from "../session/changes/open_changes.ts";
import { HeldCard, useAccessDoor } from "./access_door.tsx";
import { described, OWN_CONTROL } from "../session/access/held_control.ts";
import {
	currentSessionAdmin,
	currentSessionAttached,
	currentSessionAttachedHint,
	currentSessionAttachedTag,
	currentSessionExport,
	currentSessionExportOrReset,
	currentSessionInteract,
	currentSessionLocal,
	currentSessionLocalHint,
	currentSessionLocalTag,
	currentSessionObserve,
	currentSessionPaused,
	currentSessionTitle,
	sessionAccessAct,
	sessionAccessName,
	sessionChangesAct,
	sessionDataName,
	sessionShareAsk,
} from "../../../lib/text/session_settings.ts";
import { sessionChangesName } from "../../../lib/text/session_places.ts";

export function SessionSettings() {
	const keepHistory = useRoomsState((state) => state.keepHistory);
	const archiveTarget = useRoomsState((state) => state.archiveTarget);
	const openModalFrom = useOpenModal();
	const canInteract = useSessionPermission("interactWorkspace");
	const canReplace = useSessionPermission("replaceWorkspace");
	const canManageCustody = useSessionPermission("manageCustody");
	const accessStatus = useRoomsState((state) => state.access.status);
	const openSession = useOpenSession();
	const attached = openSession.kind === "attached";
	const canAdminister = canReplace && canManageCustody;
	const [dataOpen, setDataOpen] = useState(false);
	const [accessOpen, setAccessOpen] = useState(false);
	const [recoveryOpen, setRecoveryOpen] = useState(false);
	const canResolve = useSessionPermission("resolvePending");
	const canReadHistory = useSessionPermission("history");
	const canReadArchive = useSessionPermission("readArchive");
	const canRead = canReadHistory || (archiveTarget.kind === "peer" && canReadArchive);
	// The list's own rows decide whether it is offered, and a read that failed
	// is offered too, so the card can say what it could not read.
	const session = useSession();
	const management = useSessionManagement();
	// Everything this browser shares comes from its own access.
	const own = management.held.find((control) => control.id === OWN_CONTROL && described(control));
	const sharing = useAccessDoor();
	const open = useOpenChanges(session, canResolve || recoveryOpen);
	// A change that is only running asks nothing of its reader, and most are
	// over before a row for them could be read.
	const asks = open.failure !== "" || open.changes.some((change) => change.act != null || change.letGo);
	const lasting = useProgress(open.changes.length > 0);
	const unfinished = asks || lasting;
	const reading = canResolve && open.rows == null && open.failure === "";
	// Read only is what the last arm here means, so a capability carrying nothing
	// has to be answered before it. While paused, this said the link was read
	// only, its future state rather than its present one.
	const accessSaid = accessStatus === "paused"
		? currentSessionPaused
		: accessStatus !== "active"
		? sessionNotices[accessStatus]
		: canAdminister
		? currentSessionAdmin
		: canInteract
		? currentSessionInteract
		: currentSessionObserve;
	return (
		<>
			<h3 className="well-title overline" id="currentSessionLegend">{currentSessionTitle}</h3>
			<div className="group well" role="group" aria-labelledby="currentSessionLegend">
				<div className="launch">
					<span className="launch-mark" aria-hidden="true">
						{reading ? <span className="progress-ring" /> : <Icon name="session" size={18} />}
					</span>
					<div className="launch-copy">
						<p className="launch-title">
							<span>
								{attached ? currentSessionAttached : currentSessionLocal}
							</span>
							<span className="tag">
								{attached ? currentSessionAttachedTag : currentSessionLocalTag}
							</span>
						</p>
						<p className="hint guidance">
							{attached ? currentSessionAttachedHint(accessSaid) : currentSessionLocalHint}
						</p>
					</div>
				</div>
				<EntryActs busy={reading}>
					<li className="entry">
						<div className="entry-head" data-one-line>
							<span className="entry-name">{sessionAccessName}</span>
							<div className="actions">
								<Button
									id="sessionAccessOpen"
									type="button"
									variant="quiet"
									onClick={(event) => openModalFrom(event.currentTarget, () => setAccessOpen(true))}
								>
									{sessionAccessAct}
								</Button>
								{!attached && (
									<Button
										id="sessionShareOpen"
										type="button"
										disabled={own == null}
										onClick={(event) => {
											if (own != null) sharing.go(event, { kind: "issue", control: own });
										}}
									>
										{sessionShareAsk}
									</Button>
								)}
							</div>
						</div>
					</li>
					<EntryAct
						name={sessionDataName}
						id="sessionDataOpen"
						act={canAdminister ? currentSessionExportOrReset : currentSessionExport}
						onClick={(event) => openModalFrom(event.currentTarget, () => setDataOpen(true))}
					/>
					{/* Last, because it waits for a read and would push the others down. */}
					{canResolve && unfinished && (
						<EntryAct
							name={sessionChangesName}
							id="sessionChangesOpen"
							act={sessionChangesAct}
							onClick={(event) => openModalFrom(event.currentTarget, () => setRecoveryOpen(true))}
						/>
					)}
				</EntryActs>
			</div>
			{(!attached || canAdminister || canRead) && (
				<HistorySettings
					canConfigure={!attached || canAdminister}
					canRead={canRead}
					keepHistory={keepHistory}
					archiveTarget={archiveTarget}
				/>
			)}
			<SessionMoves attached={attached} />
			<SessionAccessModal open={accessOpen} onClose={() => setAccessOpen(false)} />
			{sharing.door != null && sharing.door.kind !== "hold" && (
				<HeldCard
					key={sharing.opening}
					door={sharing.door}
					open={sharing.open}
					onClose={sharing.close}
					onGone={sharing.release}
				/>
			)}
			<SessionRecoveryModal
				offered={canResolve && unfinished}
				read={open}
				open={recoveryOpen}
				onClose={() => setRecoveryOpen(false)}
				dismissWhenEmpty={false}
			/>
			<SessionDataModal
				open={dataOpen}
				sharedSession={attached}
				canAdminister={canAdminister}
				onClose={() => setDataOpen(false)}
			/>
		</>
	);
}
