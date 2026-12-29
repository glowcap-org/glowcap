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
	historyArchivePeerLabel,
	historyArchivePeerTitle,
	historyBuiltInSession,
	historyKeepLabel,
	historyOffSession,
	historyOnSession,
	historyOnSessionOff,
	historyPeerConnecting,
	historyPeerDurable,
	historyPeerLead,
	historyPeerSaved,
	historyPeerUnavailable,
} from "../../../lib/text/holdings.ts";
import {
	historyArchiveTitle,
	historyChangePeerAsk,
	historyKeptBy,
	historyKeptByOff,
	historyOwnedSession,
	historyPeerCommit,
	historyPeerModalLead,
	historyPeerSessionRetains,
	historyPeerTaken,
	historyPeerUnavailableSaid,
	historyUsePeerAsk,
	historyUseSessionArchive,
} from "../../../lib/text/session_settings.ts";
import { historyReadAgain, historyTitle } from "../../../lib/text/session_places.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { Button } from "../Button.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { useOpenModal } from "../modal.ts";
import { useServerGate } from "../hooks.ts";
import { linkNeedsServer } from "../application.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";
import { Said } from "../Said.tsx";
import { Switch } from "../Switch.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Submodal } from "../Submodal.tsx";
import { useChangeGroup, useCommitments } from "../commitment.tsx";
import { useFormSave } from "../form_save.ts";
import { pressRefused, sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Input } from "../Input.tsx";

/** The peer that keeps the messages can't be reached, which is news and not guidance. */
function archiveLost({ kind, status }: ArchiveTargetView): boolean {
	return kind === "peer" && status === "unavailable";
}

/** Where history is written now, said once. What the switch would change is
 * said only to a reader who is shown the switch. */
function historySaid(
	keepHistory: boolean,
	archiveTarget: ArchiveTargetView,
	canConfigure: boolean,
): string {
	if (!keepHistory) {
		return historyOffSession;
	}
	if (archiveTarget.kind === "owned") {
		return canConfigure ? `${historyOnSession} ${historyOnSessionOff}` : historyOnSession;
	}
	// What this access may read does not change who keeps the messages.
	if (!archiveLost(archiveTarget)) {
		const kept = historyKeptBy(archiveTarget.label);
		return canConfigure ? `${kept} ${historyKeptByOff}` : kept;
	}
	return historyPeerUnavailableSaid;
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
	const keep = useAsyncAction(
		() => session.setKeepHistory(!keepHistory),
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
							onClick={toggle}
						/>
					</div>
				)}
				<TextLine id="historyWhere" guidance={!(keepHistory && archiveLost(archiveTarget))}>
					{historySaid(keepHistory, archiveTarget, canConfigure)}
				</TextLine>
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

export function ArchiveHolding({ archiveTarget }: { archiveTarget: ArchiveTargetView }) {
	const openModalFrom = useOpenModal();
	const session = useRoomsSession();
	const [peerOpen, setPeerOpen] = useState(false);
	const onPeer = archiveTarget.kind === "peer";
	const own = useAsyncAction(
		() => session.useOwnedArchive(),
		useLateRefusal((why) => pressRefused(historyUseSessionArchive, why)),
	);
	return (
		<>
			<h3 className="well-title overline" id="archiveHoldingLegend">{historyArchiveTitle}</h3>
			<div className="group well" role="group" aria-labelledby="archiveHoldingLegend">
				<div className="entry-head">
					<span className="entry-name">
						{onPeer ? archiveTarget.label : historyBuiltInSession}
					</span>
					{onPeer && <span className="tag">{historyPeerSaved}</span>}
				</div>
				<TextLine guidance={!onPeer}>
					{onPeer
						? archiveTarget.status === "unavailable"
							? historyPeerUnavailable
							: archiveTarget.status === "denied"
							? archiveTarget.error
							: archiveTarget.status === "connecting"
							? historyPeerConnecting
							: historyPeerDurable
						: historyOwnedSession}
				</TextLine>
				<div className="actions">
					{onPeer && (
						<Button
							type="button"
							variant="quiet"
							busy={own.busy}
							onClick={() => void own.run()}
						>
							{historyUseSessionArchive}
						</Button>
					)}
					<Button
						id="archivePeerOpen"
						type="button"
						variant="quiet"
						disabled={own.busy}
						onClick={(event) => openModalFrom(event.currentTarget, () => setPeerOpen(true))}
					>
						{onPeer ? historyChangePeerAsk : historyUsePeerAsk}
					</Button>
				</div>
				{own.why !== "" && <Said kind="failure">{own.why}</Said>}
			</div>
			<ArchivePeerModal
				open={peerOpen}
				onClose={() => setPeerOpen(false)}
			/>
		</>
	);
}

function ArchivePeerModal(
	{ open, onClose }: { open: boolean; onClose(): void },
) {
	const session = useRoomsSession();
	const serverGate = useServerGate();
	const commitments = useCommitments();
	const [link, setLink] = useState("");
	const [taken, setTaken] = useState("");
	const { save, settling } = useFormSave(
		async () => {
			setTaken("");
			const refused = await session.takeArchivePeer(link);
			if (refused === "") {
				setLink("");
				setTaken(historyPeerTaken);
			}
			return refused;
		},
		(why) => pressRefused(historyPeerCommit, why),
		open,
	);
	useChangeGroup("settings-archive-peer", {
		dirty: link !== "",
		discard: () => {
			setLink("");
			save.clear();
			setTaken("");
		},
		settling,
	});
	const take = () => {
		// An archive peer is reached at the address its capability names, so
		// one this browser cannot open on its own needs the Rooms server first.
		if (linkNeedsServer(link.trim()) && serverGate(serverNeedAddress) == null) return;
		void save.run();
	};
	return (
		<Submodal
			title={historyArchivePeerTitle}
			titleId="archivePeerTitle"
			className="archive-peer-modal"
			open={open}
			onClose={() => commitments.request(onClose, { only: ["settings-archive-peer"] })}
		>
			<p className="lead guidance">{historyPeerModalLead}</p>
			<form
				id="archivePeerForm"
				className="group well"
				onSubmit={(event) => {
					event.preventDefault();
					take();
				}}
			>
				<Field
					id="archivePeerLink"
					label={historyArchivePeerLabel}
					hint={historyPeerLead}
					said={save.why}
				>
					{(wiring) => (
						<Input
							id={wiring.id}
							{...addressField}
							aria-describedby={wiring.describedBy}
							aria-invalid={wiring.invalid}
							value={link}
							busy={save.busy}
							onChange={(event) => {
								setLink(event.currentTarget.value);
								save.clear();
								setTaken("");
							}}
							placeholder={sturdyrefPlaceholder}
						/>
					)}
				</Field>
				<TextLine guidance>{historyPeerSessionRetains}</TextLine>
				<div className="actions" data-fill>
					<Button type="submit" size="large" busy={save.busy} disabled={link.trim() === ""}>
						{historyPeerCommit}
					</Button>
				</div>
				{taken !== "" && <Said id="archivePeerTaken" kind="success">{taken}</Said>}
			</form>
		</Submodal>
	);
}
