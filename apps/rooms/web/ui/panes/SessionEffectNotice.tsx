// Persistent promotion for durable operations that require an explicit choice.
// The list its card shows loads once the notice shows, off the returning page's
// path. Until the list arrives, the card shows the page's loading sheen, or
// says the load failed and offers to try again.

import { type ComponentType, useCallback, useState } from "react";
import { Button } from "../Button.tsx";
import { useRoomsState } from "../hooks.ts";
import { useOpenModal } from "../modal.ts";
import { useTextArrival } from "../text_arrival.ts";
import { loadSessionRecovery } from "../chunks.ts";
import { type ChunkLoad, ChunkPending, useChunk } from "../chunk_load.tsx";
import { RecoveryDialog } from "./RecoveryDialog.tsx";
import { sessionEffectMany, sessionEffectOne, unfinishedChanges } from "../../../lib/text/page.ts";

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

/** The card, whose list loads from the moment the notice offers it. Once the
 * card has been `shown`, it stays to play its own close. Its dialog opens
 * once: the list takes the loading sheen's place in it (`RecoveryCardBody`). */
function RecoveryCard({ open, shown, onClose, count }: {
	open: boolean;
	shown: boolean;
	onClose: () => void;
	count: number;
}) {
	const { load, again } = useChunk(loadSessionRecovery, open, "unfinished-changes-unavailable");
	if (!shown) return null;
	return (
		<RecoveryDialog open={open} onClose={onClose} count={count}>
			<RecoveryCardBody load={load} again={again} open={open} onClose={onClose} />
		</RecoveryDialog>
	);
}

/** What the card's dialog holds over `load`: the list once it arrives, the
 * loading sheen until then, or the way to ask for it again (`again`). */
export function RecoveryCardBody({ load, again, open, onClose }: {
	load: ChunkLoad<ComponentType<{ open: boolean; onClose(): void }>>;
	again: () => void;
	open: boolean;
	onClose: () => void;
}) {
	if (load.state === "ready") return <load.Part open={open} onClose={onClose} />;
	return <ChunkPending load={load} again={again} part={unfinishedChanges} />;
}
