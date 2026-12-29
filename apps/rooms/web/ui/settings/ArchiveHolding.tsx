// The archive that keeps this session's messages: the one built in, or a peer
// reached by a pasted link.

import { TextLine } from "../TextLine.tsx";
import { useState } from "react";
import {
	historyArchivePeerLabel,
	historyArchivePeerTitle,
	historyBuiltInSession,
	historyPeerConnecting,
	historyPeerDurable,
	historyPeerLead,
	historyPeerSaved,
	historyPeerUnavailable,
} from "../../../lib/text/holdings.ts";
import {
	historyArchiveTitle,
	historyChangePeerAsk,
	historyOwnedSession,
	historyPeerCommit,
	historyPeerModalLead,
	historyPeerSessionRetains,
	historyPeerTaken,
	historyUsePeerAsk,
	historyUseSessionArchive,
} from "../../../lib/text/session_settings.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { Button } from "../Button.tsx";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { useOpenModal } from "../modal.ts";
import { useServerGate } from "../hooks.ts";
import { linkNeedsServer } from "../application.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";
import { Said } from "../Said.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { LinkForm } from "./LinkForm.tsx";
import { Submodal } from "../Submodal.tsx";
import { useChangeGroup, useCommitments } from "../commitment.tsx";
import { useFormSave } from "../form_save.ts";
import { pressRefused } from "../../../lib/text/controls.ts";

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
			<LinkForm
				formId="archivePeerForm"
				id="archivePeerLink"
				label={historyArchivePeerLabel}
				hint={historyPeerLead}
				commit={historyPeerCommit}
				link={link}
				onLink={(next) => {
					setLink(next);
					save.clear();
					setTaken("");
				}}
				save={save}
				onTake={take}
				note={<TextLine guidance>{historyPeerSessionRetains}</TextLine>}
			>
				{taken !== "" && <Said id="archivePeerTaken" kind="success">{taken}</Said>}
			</LinkForm>
		</Submodal>
	);
}
