// Persistent promotion for durable operations that require an explicit choice.

import { useCallback, useState } from "react";
import { Button } from "../../controls/Button.tsx";
import { useRoomsState } from "../../state/use_state.ts";
import { useOpenModal } from "../../behavior/modal.ts";
import { useLayerOpen } from "../../behavior/use_layer.ts";
import { useTextArrival } from "../../behavior/text_arrival.ts";
import { SessionRecoveryModal } from "./SessionRecovery.tsx";
import { sessionEffectMany, sessionEffectOne, sessionEffectReview } from "../../../../lib/text/page.ts";

export function SessionEffectNotice() {
	const effects = useRoomsState((state) => state.sessionEffects);
	const settingsOpen = useLayerOpen("settings");
	const openModalFrom = useOpenModal();
	const [reviewing, setReviewing] = useState(false);
	const closeReview = useCallback(() => setReviewing(false), []);
	const count = effects.length;
	const said = count === 0 ? "" : count === 1 ? sessionEffectOne : sessionEffectMany(count);
	const copy = useTextArrival<HTMLParagraphElement>(settingsOpen ? "" : said);
	return (
		<>
			{count > 0 && !settingsOpen && (
				<div className="session-effect-notice" role="status" aria-live="polite">
					<p ref={copy}>{said}</p>
					<Button
						id="sessionEffectReview"
						variant="quiet"
						onClick={(event) => openModalFrom(event.currentTarget, () => setReviewing(true))}
					>
						{sessionEffectReview}
					</Button>
				</div>
			)}
			<SessionRecoveryModal offered={count > 0} open={reviewing} onClose={closeReview} />
		</>
	);
}
