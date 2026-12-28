// Issued archive-peer shares: independently revocable Host publications.

import { useMemo, useState } from "react";
import type { ArchiveDurableShareView } from "../../../lib/archive/facet.ts";
import { useAnswer } from "../answer.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { revokeRefused } from "../../../lib/text/controls.ts";
import { useAskedAction } from "../late_refusal.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { CopyField } from "../Copy.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Said } from "../Said.tsx";
import { useProgress } from "../presentation.ts";
import { partTryAgain } from "../../../lib/text/page.ts";
import {
	archiveShareKeep,
	archiveShareRevoke,
	archiveShareRevokeAsk,
	archiveShareRevokeLabel,
	archiveShareRevokeSay,
	archiveSharesEmpty,
	archiveSharesLead,
	archiveSharesReading,
	archiveSharesTitle,
} from "../../../lib/text/holdings.ts";

/** Whether there is a peer on the other end to ask. */
function reachesPeer(target: ArchiveTargetView): boolean {
	return target.kind === "peer" && target.status === "connected";
}

export function IssuedArchiveShares({ archiveTarget }: { archiveTarget: ArchiveTargetView }) {
	const session = useRoomsSession();
	// The question is put to one target and not to whether a peer is reached.
	// The list is that peer's, so another connected peer has another list.
	const ask = useMemo(
		() => reachesPeer(archiveTarget) ? () => session.listIssuedArchiveShares() : null,
		[session, archiveTarget],
	);
	const { value, refused: unread, reading, again } = useAnswer(ask);
	const slow = useProgress(value == null && unread == null);
	/** The links revoked here, which are gone before the list is read again. */
	const [revoked, setRevoked] = useState<readonly string[]>([]);
	const shares = value?.filter(({ id }) => !revoked.includes(id));
	if (ask == null) return null;
	return (
		<>
			<h3 className="well-title overline" id="issuedArchiveSharesLegend">{archiveSharesTitle}</h3>
			<div className="group well" role="group" aria-labelledby="issuedArchiveSharesLegend">
				<p className="hint guidance">{archiveSharesLead}</p>
				{shares == null
					? unread == null && (
						<p className="empty" role="status" data-quiet={!slow || undefined}>{archiveSharesReading}</p>
					)
					: shares.length === 0
					? <p className="empty">{archiveSharesEmpty}</p>
					: (
						<ul className="entries">
							{shares.map((share) => (
								<IssuedShare
									key={share.id}
									share={share}
									onRevoked={() => {
										setRevoked((ids) => [...ids, share.id]);
										again();
									}}
								/>
							))}
						</ul>
					)}
				{unread != null && (
					<>
						<Said id="issuedArchiveSharesUnread" kind="failure">{unread}</Said>
						<div className="actions">
							<Button variant="quiet" busy={reading} onClick={again}>{partTryAgain}</Button>
						</div>
					</>
				)}
			</div>
		</>
	);
}

/** One link this archive issued, with the act that ends it. */
function IssuedShare({ share, onRevoked }: { share: ArchiveDurableShareView; onRevoked: () => void }) {
	const session = useRoomsSession();
	const { asking, ask, act: revoke, question } = useAskedAction(async () => {
		const refused = await session.revokeIssuedArchiveShare(share.id);
		if (refused === "") onRevoked();
		return refused;
	}, (why) => revokeRefused(share.label, why));
	return (
		<li className="entry">
			<div className="entry-head">
				<span className="entry-name">{share.label}</span>
			</div>
			<CopyField id={`issuedArchiveShare-${share.id}`} text={share.sturdyref} label={`Copy ${share.label}`} />
			{asking
				? (
					<Confirm
						label={archiveShareRevokeLabel(share.label)}
						say={archiveShareRevokeSay}
						keep={archiveShareKeep}
						commit={archiveShareRevoke}
						{...question}
					/>
				)
				: (
					<div className="actions">
						<Button
							id={`issuedArchiveShareRevoke-${share.id}`}
							variant="quiet"
							onClick={() => ask(true)}
						>
							{archiveShareRevokeAsk}
						</Button>
					</div>
				)}
			{revoke.why !== "" && <Said kind="failure">{revoke.why}</Said>}
		</li>
	);
}
