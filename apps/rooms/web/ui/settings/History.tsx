// Where this session's messages are kept.
//
// One switch answers whether anything is kept at all and one sentence under it
// says where. Choosing the archive capability lives under Holdings. Policy and
// authority therefore do not masquerade as one setting.
//
// The sentence is written for the state the reader is in, including the state
// where nothing is being kept: a switch that is off under a sentence about
// where messages are kept is a page describing someone else's session.

import { TextLine } from "../TextLine.tsx";
import { useState } from "react";
import {
	historyErase,
	historyKeep,
	historyKeepLabel,
	historyOffSession,
	historyOnSession,
	historyOnSessionOff,
} from "../../../lib/text/holdings.ts";
import { historyKeptBy, historyKeptByOff, historyPeerUnavailableSaid } from "../../../lib/text/session_settings.ts";
import { historyReadAgain, historyTitle } from "../../../lib/text/session_places.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { Said } from "../Said.tsx";
import { Switch } from "../Switch.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { pressRefused } from "../../../lib/text/controls.ts";

/** The peer that keeps the messages can't be reached, which is news and not guidance. */
function archiveLost({ kind, status }: ArchiveTargetView): boolean {
	return kind === "peer" && status === "unavailable";
}

/** Where history is written now, said once. */
function historySaid(keepHistory: boolean, archiveTarget: ArchiveTargetView): string {
	if (!keepHistory) return historyOffSession;
	if (archiveTarget.kind === "owned") return historyOnSession;
	// What this access may read does not change who keeps the messages.
	return archiveLost(archiveTarget) ? historyPeerUnavailableSaid : historyKeptBy(archiveTarget.label);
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
	const session = useRoomsSession();
	const [under, setUnder] = useState(archiveTarget.status);
	const [asking, setAsking] = useState(false);
	const keep = useAsyncAction(
		() => session.setKeepHistory(!keepHistory).then(() => setAsking(false)),
		useLateRefusal((why) => pressRefused(historyKeepLabel, why)),
	);
	const again = useAsyncAction(
		() => session.retryHistory(),
		useLateRefusal((why) => pressRefused(historyReadAgain, why)),
	);
	const busy = keep.busy || again.busy;
	const failure = keep.why || standingReply(again.why, under, archiveTarget.status) || archiveTarget.error;
	const toggle = () => {
		again.clear();
		void keep.run();
	};
	const retry = () => {
		keep.clear();
		setUnder(archiveTarget.status);
		void again.run();
	};

	return (
		<>
			<h3 className="well-title overline" id="historyLegend">{historyTitle}</h3>
			<div className="group well" role="group" aria-labelledby="historyLegend">
				{failure !== "" && <Said kind="failure">{failure}</Said>}
				{canConfigure && (
					<div className="switch-row">
						<span className="entry-name" id="keepHistoryLegend">{historyKeepLabel}</span>
						<Switch
							id="keepHistoryToggle"
							checked={keepHistory}
							label={historyKeepLabel}
							busy={busy}
							aria-labelledby="keepHistoryLegend"
							// Turning it off erases what is saved, so it asks first.
							onClick={() => keepHistory ? setAsking(!asking) : toggle()}
						/>
					</div>
				)}
				<TextLine id="historyWhere" guidance={!(keepHistory && archiveLost(archiveTarget))}>
					{historySaid(keepHistory, archiveTarget)}
				</TextLine>
				{asking && keepHistory && canConfigure && (
					<Confirm
						label={historyKeepLabel}
						say={archiveTarget.kind === "owned" ? historyOnSessionOff : historyKeptByOff}
						keep={historyKeep}
						commit={historyErase}
						commitId="historyErase"
						busy={keep.busy}
						onKeep={() => setAsking(false)}
						onCommit={toggle}
					/>
				)}
				{canRead && archiveTarget.status === "unavailable" && (
					<div className="actions">
						<Button
							id="historyReadAgain"
							busy={busy}
							onClick={retry}
						>
							{historyReadAgain}
						</Button>
					</div>
				)}
			</div>
		</>
	);
}
