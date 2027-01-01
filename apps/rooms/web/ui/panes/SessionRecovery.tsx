// Durable work that stopped before it finished, on a card of its own. An
// unknown upstream outcome stays unknown until the original observation
// resumes. The card holds the reads and the acts, which go on after it closes,
// and says when the session's updates stopped. The rest of what it says
// (`SessionRecoveryBody.tsx`) loads as its own part.
import { Suspense, useEffect, useRef } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import { useOpenChanges } from "../session/managed/changes/open_changes.ts";
import { recoveryRetryUpdates, recoveryTitle, recoveryUpdatesStopped } from "../../../lib/text/recovery.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { useRecoveryActs } from "./recovery_acts.ts";
import { arriving, kept, prefetch } from "../behavior/lazy.ts";
import { Button } from "../controls/Button.tsx";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";
import { Refusal } from "../controls/Refusal.tsx";
import { Submodal } from "../controls/Submodal.tsx";

/** What the card says, which loads once there is something to review. */
const loadRecoveryBody = kept(() => import("./SessionRecoveryBody.tsx"));

const SessionRecoveryBody = arriving(loadRecoveryBody, (module) => module.SessionRecoveryBody);

export function SessionRecoveryModal(
	{ offered, open, onClose, dismissWhenEmpty = true }: {
		/** The way into the card is on screen, so its body is fetched ahead of the press. */
		offered: boolean;
		open: boolean;
		onClose(): void;
		dismissWhenEmpty?: boolean;
	},
) {
	const session = useManagedSession();
	const close = useRef<HTMLButtonElement>(null);
	const acts = useRecoveryActs(session, open);
	useEffect(() => {
		if (offered || open) prefetch(loadRecoveryBody);
	}, [offered, open]);
	// The rows, read while the card is open and re-read as the session changes.
	const changes = useOpenChanges(session, open);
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
			<ErrorBoundary part={title}>
				<Suspense fallback={<LoadingSurface what={title} layout="pane" />}>
					<SessionRecoveryBody
						open={open}
						read={changes}
						acts={acts}
						onLeft={() => close.current?.focus({ preventScroll: true })}
					/>
				</Suspense>
			</ErrorBoundary>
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
