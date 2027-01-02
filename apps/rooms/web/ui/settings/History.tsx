// Whether this session's messages are kept, and where: in the session itself,
// or in an archive peer reached by a link.
//
// The sentence is written for the state the reader is in, including the state
// where nothing is being kept: a switch that is off under a sentence about
// where messages are kept is a page describing someone else's session.

import { useState } from "react";
import {
	historyArchivePeerTitle,
	historyChangePeerAsk,
	historyChoosePeerAsk,
	historyErase,
	historyKeep,
	historyKeepLabel,
	historyKeptByPeer,
	historyKeptByPeerOff,
	historyOffSession,
	historyOnSession,
	historyOnSessionOff,
	historyPeerConnecting,
	historyPeerUnavailable,
	historySessionArchive,
	historySwitchBack,
	historySwitchBackRefused,
} from "../../../lib/text/session_settings.ts";
import { historyReadAgain, historyTitle } from "../../../lib/text/session_places.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import type { ArchiveTargetView } from "../state/chat/archive_model.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { useSessionActs } from "../session/acts.ts";
import { EntryAct, EntryActs } from "../controls/EntryAct.tsx";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { Said } from "../controls/Said.tsx";
import { Switch } from "../controls/Switch.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { ArchivePeerModal } from "./ArchivePeer.tsx";

/** The peer that keeps the messages can't be reached, which is news and not guidance. */
function archiveLost({ kind, status }: ArchiveTargetView): boolean {
	return kind === "peer" && status === "unavailable";
}

/** Where history is written now, said once. */
function historySaid(keepHistory: boolean, archiveTarget: ArchiveTargetView): string {
	if (!keepHistory) return historyOffSession;
	if (archiveTarget.kind === "owned") return historyOnSession;
	if (archiveLost(archiveTarget)) return historyPeerUnavailable;
	// What this access may read does not change who keeps the messages.
	return archiveTarget.status === "connecting" ? historyPeerConnecting : historyKeptByPeer;
}

/** A retry's reply stands only while the archive status it was asked under
 * holds, because a read that settled since says more. */
export function standingReply(why: string, under: ArchiveTargetView["status"], status: typeof under): string {
	return under === status ? why : "";
}

export function HistorySettings(
	{ keepHistory, archiveTarget, canConfigure, canRead }: {
		canConfigure: boolean;
		canRead: boolean;
		keepHistory: boolean;
		archiveTarget: ArchiveTargetView;
	},
) {
	const acts = useSessionActs();
	const openModalFrom = useOpenModal();
	const [under, setUnder] = useState(archiveTarget.status);
	const [asking, setAsking] = useState(false);
	const [peerOpen, setPeerOpen] = useState(false);
	const keep = useAsyncAction(
		() => acts.setKeepHistory(!keepHistory).then(() => setAsking(false)),
		useLateRefusal((why) => pressRefused(historyKeepLabel, why)),
	);
	const again = useAsyncAction(
		() => acts.retryHistory(),
		useLateRefusal((why) => pressRefused(historyReadAgain, why)),
	);
	const own = useAsyncAction(
		() => acts.selectOwnedArchive(),
		useLateRefusal(historySwitchBackRefused),
	);
	const buttons = [keep, again, own];
	const busy = buttons.some((button) => button.busy);
	const press = (act: typeof keep) => {
		for (const other of buttons) other.clear();
		void act.run();
	};
	const failure = keep.why || own.why || standingReply(again.why, under, archiveTarget.status) || archiveTarget.error;
	const onPeer = archiveTarget.kind === "peer";
	const erasing = asking && keepHistory;

	return (
		<>
			<h3 className="well-title overline" id="historyLegend">{historyTitle}</h3>
			<div className="group well" role="group" aria-labelledby="historyLegend">
				{failure !== "" && <Said kind="failure">{failure}</Said>}
				{canConfigure && (
					<div className="switch-row">
						<span className="entry-name" id="keepHistoryLegend">{historyKeepLabel}</span>
						{!erasing && (
							<Switch
								id="keepHistoryToggle"
								checked={keepHistory}
								label={historyKeepLabel}
								busy={busy}
								aria-labelledby="keepHistoryLegend"
								// Turning it off erases what is saved, so it asks first.
								onClick={() => keepHistory ? setAsking(true) : press(keep)}
							/>
						)}
					</div>
				)}
				<TextLine id="historyWhere" guidance>
					{historySaid(keepHistory, archiveTarget)}
				</TextLine>
				{erasing && canConfigure && (
					<Confirm
						label={historyKeepLabel}
						say={onPeer ? historyKeptByPeerOff : historyOnSessionOff}
						keep={historyKeep}
						commit={historyErase}
						keepId="historyKeep"
						commitId="historyErase"
						busy={keep.busy}
						onKeep={() => setAsking(false)}
						onCommit={() => press(keep)}
					/>
				)}
				{canRead && archiveTarget.status === "unavailable" && (
					<div className="actions">
						<Button
							id="historyReadAgain"
							busy={again.busy}
							disabled={busy}
							onClick={() => {
								setUnder(archiveTarget.status);
								press(again);
							}}
						>
							{historyReadAgain}
						</Button>
					</div>
				)}
				{canConfigure && (
					<EntryActs>
						<EntryAct
							name={historyArchivePeerTitle}
							id="archivePeerOpen"
							act={onPeer ? historyChangePeerAsk : historyChoosePeerAsk}
							disabled={busy}
							onClick={(event) => openModalFrom(event.currentTarget, () => setPeerOpen(true))}
						/>
						{onPeer && (
							<EntryAct
								name={historySessionArchive}
								id="sessionArchiveUse"
								act={historySwitchBack}
								busy={own.busy}
								disabled={busy}
								onClick={() => press(own)}
							/>
						)}
					</EntryActs>
				)}
			</div>
			{canConfigure && <ArchivePeerModal open={peerOpen} onClose={() => setPeerOpen(false)} />}
		</>
	);
}
