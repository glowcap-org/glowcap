// The card that takes a link to an archive peer, which then keeps this
// session's messages in place of the built-in archive.

import { useState } from "react";
import {
	historyArchivePeerLabel,
	historyArchivePeerTitle,
	historyPeerCommit,
	historyPeerLead,
	historyPeerModalLead,
	historyPeerSessionRetains,
	historyPeerTaken,
} from "../../../lib/text/session_settings.ts";
import { pressRefused } from "../../../lib/text/controls.ts";
import { serverNeedAddress } from "../../../lib/text/session.ts";
import { linkNeedsServer } from "../rust/application.ts";
import { useChangeGroup, useCommitments } from "../behavior/commitment.tsx";
import { useSessionActs } from "../session/acts.ts";
import { useFormSave } from "../behavior/form_save.ts";
import { useServerGate } from "../state/use_state.ts";
import { Said } from "../controls/Said.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { LinkForm } from "./LinkForm.tsx";

export function ArchivePeerModal(
	{ open, onClose }: { open: boolean; onClose(): void },
) {
	const acts = useSessionActs();
	const serverGate = useServerGate();
	const commitments = useCommitments();
	const [link, setLink] = useState("");
	const [taken, setTaken] = useState("");
	const { save, settling } = useFormSave(
		async () => {
			setTaken("");
			const refused = await acts.takeArchivePeer(link);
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
