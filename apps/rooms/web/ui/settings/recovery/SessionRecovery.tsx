// Durable work that stopped before it finished, on a card of its own. An
// unknown upstream outcome stays unknown until the original observation
// resumes. The card holds the reads and the acts, which go on after it closes,
// and says when the session's updates stopped. The rest of what it says
// (`SessionRecoveryBody.tsx`) loads as its own part.
import { useEffect, useRef } from "react";
import { useLast } from "../../behavior/modal.ts";
import { useSession } from "../../session/context.tsx";
import { useOpenChanges } from "../../session/changes/open_changes.ts";
import { recoveryRetryUpdates, recoveryTitle, recoveryUpdatesStopped } from "../../../../lib/text/recovery.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import { useRecoveryActs } from "./recovery_acts.ts";
import { arriving, kept, prefetch } from "../../behavior/lazy.ts";
import { Button } from "../../controls/Button.tsx";
import { LatePart } from "../../controls/Loading.tsx";
import { Refusal } from "../../controls/Refusal.tsx";
import { Submodal } from "../../controls/Submodal.tsx";

/** What the card says, which loads once there is something to review. */
const loadRecoveryBody = kept(() => import("./SessionRecoveryBody.tsx"));

const SessionRecoveryBody = arriving(loadRecoveryBody, (module) => module.SessionRecoveryBody);

export function SessionRecoveryModal(
	{ offered, open, onClose, read, dismissWhenEmpty = true }: {
		/** Settings already follows this inventory while offering the card. */
		read?: ReturnType<typeof useOpenChanges>;
		/** The way into the card is on screen, so its body is fetched ahead of the press. */
		offered: boolean;
		open: boolean;
		onClose(): void;
		dismissWhenEmpty?: boolean;
	},
) {
	const session = useSession();
	const close = useRef<HTMLButtonElement>(null);
	const acts = useRecoveryActs(session, open);
	useEffect(() => {
		if (offered || open) prefetch(loadRecoveryBody);
	}, [offered, open]);
	// A notice has no inventory of its own. Keep the last visible rows
	// during exit so closing the dialog never flashes a new loading state.
	const own = useOpenChanges(session, open && read == null);
	const visible = open ? read ?? own : null;
	const last = useLast(visible);
	const changes = last ?? own;
	// The card closes itself once a read finds nothing open and nothing left
	// to say, not when the notice's count dips: a row being recovered stays
	// open until it lands.
	const empty = changes.rows != null && changes.changes.length === 0 && Object.keys(acts.ended).length === 0;
	useEffect(() => {
		if (open && empty && dismissWhenEmpty) onClose();
	}, [open, empty, dismissWhenEmpty, onClose]);
	const title = recoveryTitle(changes.changes.length);
	return (
		<Submodal
			title={title}
			titleId="sessionRecoveryTitle"
			className="session-recovery-modal"
			closeRef={close}
			open={open}
			onClose={onClose}
		>
			<LatePart what={title}>
				<SessionRecoveryBody
					open={open}
					read={changes}
					acts={acts}
					onLeft={() => close.current?.focus({ preventScroll: true })}
				/>
			</LatePart>
			{session.updatesFailure != null && (
				<Refusal kind="warning" said={recoveryUpdatesStopped(refusalText(session.updatesFailure))}>
					<Button
						variant="quiet"
						busy={session.updatesRetrying}
						onClick={() =>
							session.retryUpdates()}
					>
						{recoveryRetryUpdates}
					</Button>
				</Refusal>
			)}
		</Submodal>
	);
}
