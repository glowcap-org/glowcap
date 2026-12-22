// Issued archive-peer shares: independently revocable Host publications.

import { useEffect, useRef, useState } from "react";
import type { ArchiveDurableShareView } from "../../../lib/archive/facet.ts";
import type { ArchiveTargetView } from "../archive_model.ts";
import { revokeRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { useAsyncAction } from "../async_action.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { CopyField } from "../Copy.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { Said } from "../Said.tsx";
import { refusalText } from "../../../lib/text/failure.ts";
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
} from "../../../lib/text/settings.ts";

/** Whether there is a peer on the other end to ask. */
function reachesPeer(target: ArchiveTargetView): boolean {
	return target.kind === "peer" && target.status === "connected";
}

export function IssuedArchiveShares({ archiveTarget }: { archiveTarget: ArchiveTargetView }) {
	const session = useRoomsSession();
	/** What the archive last answered, or null before it has. */
	const [shares, setShares] = useState<readonly ArchiveDurableShareView[] | null>(null);
	const [unread, setUnread] = useState("");
	const [revision, setRevision] = useState(0);
	const [reading, setReading] = useState(false);
	const generation = useRef(0);
	const target = useRef(archiveTarget);
	useEffect(() => {
		const own = ++generation.current;
		if (target.current !== archiveTarget) {
			target.current = archiveTarget;
			setShares(null);
			setUnread("");
		}
		// On the whole target, not on whether a peer is reached: the list is
		// that peer's, so leaving one connected peer for another is a new list
		// even though "reached" never changed. A dependency of only the boolean
		// kept the first peer's shares up under the second's name.
		if (reachesPeer(archiveTarget)) {
			setReading(true);
			void session.listIssuedArchiveShares().then((rows) => {
				if (generation.current !== own) return;
				setShares(rows);
				setUnread("");
			}, (error) => {
				if (generation.current === own) setUnread(refusalText(error));
			}).finally(() => {
				if (generation.current === own) setReading(false);
			});
		}
		return () => {
			generation.current += 1;
		};
	}, [session, archiveTarget, revision]);
	if (!reachesPeer(archiveTarget)) return null;
	const again = () => setRevision((value) => value + 1);
	return (
		<>
			<h3 className="well-title overline" id="issuedArchiveSharesLegend">{archiveSharesTitle}</h3>
			<div className="group well" role="group" aria-labelledby="issuedArchiveSharesLegend">
				<p className="hint guidance">{archiveSharesLead}</p>
				{shares === null
					? unread === "" && <p className="empty">{archiveSharesReading}</p>
					: shares.length === 0
					? <p className="empty">{archiveSharesEmpty}</p>
					: (
						<ul className="entries">
							{shares.map((share) => (
								<IssuedShare
									key={share.id}
									share={share}
									onRevoked={() => {
										setShares((rows) => rows?.filter((row) => row.id !== share.id) ?? null);
										again();
									}}
								/>
							))}
						</ul>
					)}
				{unread !== "" && (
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
	const [asking, setAsking] = useState(false);
	const revoke = useAsyncAction(async () => {
		const refused = await session.revokeIssuedArchiveShare(share.id);
		if (refused === "") onRevoked();
		return refused;
	}, useLateRefusal((why) => revokeRefused(share.label, why)));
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
						busy={revoke.busy}
						onKeep={() => {
							revoke.clear();
							setAsking(false);
						}}
						onCommit={() => void revoke.run()}
					/>
				)
				: (
					<div className="actions">
						<Button
							id={`issuedArchiveShareRevoke-${share.id}`}
							variant="quiet"
							onClick={() => setAsking(true)}
						>
							{archiveShareRevokeAsk}
						</Button>
					</div>
				)}
			{revoke.why !== "" && <Said kind="failure">{revoke.why}</Said>}
		</li>
	);
}
