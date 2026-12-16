// Persistent promotion for durable operations that require an explicit choice.
// The card it opens loads once the notice shows, off the returning page's path.
// Until the card arrives, its own surface shows the page's loading sheen, or
// says the load failed and offers to try again.

import { useCallback, useRef, useState } from "react";
import { Button } from "../Button.tsx";
import { useRoomsState } from "../hooks.ts";
import { useHeldModal, useModalDialog, useOpenModal } from "../modal.ts";
import { useTextArrival } from "../text_arrival.ts";
import { loadSessionRecovery } from "../chunks.ts";
import { ChunkPending, type PendingChunk, useChunk } from "../chunk_load.tsx";
import { ModalCard } from "../ModalCard.tsx";
import { ModalHead } from "../ModalHead.tsx";
import { recoveryTitle, sessionEffectMany, sessionEffectOne, unfinishedChanges } from "../../../lib/text/page.ts";

export function SessionEffectNotice() {
	const effects = useRoomsState((state) => state.sessionEffects);
	const settingsOpen = useRoomsState((state) => state.settingsOpen);
	const openModalFrom = useOpenModal();
	/** Whether the card is open, or null before it first opens. */
	const [reviewing, setReviewing] = useState<boolean | null>(null);
	const closeReview = useCallback(() => setReviewing(false), []);
	const count = effects.length;
	const said = count === 0 ? "" : count === 1 ? sessionEffectOne : sessionEffectMany(count);
	const copy = useTextArrival<HTMLParagraphElement>(settingsOpen ? "" : said);
	const offered = count > 0;
	return (
		<>
			{offered && !settingsOpen && (
				<div className="session-effect-notice" role="status" aria-live="polite">
					<p ref={copy}>{said}</p>
					<Button
						id="sessionEffectReview"
						variant="quiet"
						onClick={(event) => openModalFrom(event.currentTarget, () => setReviewing(true))}
					>
						Review
					</Button>
				</div>
			)}
			{(offered || reviewing != null) && (
				<RecoveryCard open={reviewing === true} shown={reviewing != null} onClose={closeReview} count={count} />
			)}
		</>
	);
}

/** The card, whose chunk loads from the moment the notice offers it. Once the
 * card has been `shown`, it stays to play its own close. */
function RecoveryCard({ open, shown, onClose, count }: {
	open: boolean;
	shown: boolean;
	onClose: () => void;
	count: number;
}) {
	const { load, again } = useChunk(loadSessionRecovery, open, "unfinished-changes-unavailable");
	if (!shown) return null;
	if (load.state === "ready") return <load.Part open={open} onClose={onClose} />;
	return <RecoveryPending load={load} again={again} open={open} onClose={onClose} count={count} />;
}

/** The card's own surface while its chunk is on its way (`load`), or after it
 * failed, with the way to ask for it again (`again`). It titles `count`
 * changes, as the card does. */
export function RecoveryPending({ load, again, open, onClose, count }: {
	load: PendingChunk;
	again: () => void;
	open: boolean;
	onClose: () => void;
	count: number;
}) {
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, onExited);
	if (!held) return null;
	return (
		<dialog
			ref={dialog}
			className="modal"
			aria-labelledby="sessionRecoveryPendingTitle"
			onCancel={(event) => {
				event.preventDefault();
				onClose();
			}}
		>
			<ModalCard className="session-recovery-modal">
				<div className="modal-body">
					<ModalHead
						titleId="sessionRecoveryPendingTitle"
						title={recoveryTitle(count)}
						onClose={onClose}
						closeRef={close}
					/>
					<ChunkPending load={load} again={again} part={unfinishedChanges} />
				</div>
			</ModalCard>
		</dialog>
	);
}
